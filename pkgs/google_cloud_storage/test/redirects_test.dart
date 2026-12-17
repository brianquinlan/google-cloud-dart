// Copyright 2026 Google LLC
//
// Licensed under the Apache License, Version 2.0 (the "License");
// you may not use this file except in compliance with the License.
// You may obtain a copy of the License at
//
//     https://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing, software
// distributed under the License is distributed on an "AS IS" BASIS,
// WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
// See the License for the specific language governing permissions and
// limitations under the License.

/// See go/cloud-sdk:disallow-automatic-http-3xx-redirects for required test
/// cases.
@TestOn('vm')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:google_cloud_rpc/retry.dart';
import 'package:google_cloud_storage/google_cloud_storage.dart';
import 'package:test/test.dart';

/// The servers started by [_startServers].
final class _Servers {
  /// The `host:port` of the origin server, which the test sends requests to.
  final String originAuthority;

  /// The URL, on the target server, that the origin server redirects to.
  final Uri targetUrl;

  /// The number of requests that the origin server answered with a redirect.
  int redirects = 0;

  _Servers(this.originAuthority, this.targetUrl);
}

/// Starts an origin server and the target server that it redirects to.
///
/// The origin server answers every request with [statusCode] and a `Location`
/// header that points to the target server. To redirect only some requests,
/// pass [onOriginRequest], which writes the response to each request and calls
/// `redirect` for the requests that the origin server should redirect.
///
/// The target server fails the test if a request reaches it.
///
/// Both servers are closed when the test ends.
Future<_Servers> _startServers(
  int statusCode, {
  void Function(HttpRequest request, void Function() redirect)? onOriginRequest,
}) async {
  final target = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(target.close);
  final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(origin.close);

  final servers = _Servers(
    '${origin.address.address}:${origin.port}',
    Uri.http('${target.address.address}:${target.port}', '/target'),
  );

  target.listen((request) async {
    // Answer the request before failing. Otherwise the client waits for a
    // response until the test times out.
    await request.drain<void>();
    await request.response.close();
    fail('The redirect to ${request.requestedUri} was followed');
  });

  origin.listen((request) async {
    await request.drain<void>();
    void redirect() {
      servers.redirects++;
      request.response
        ..statusCode = statusCode
        ..headers.set(HttpHeaders.locationHeader, servers.targetUrl.toString())
        ..write('Redirected');
    }

    if (onOriginRequest == null) {
      redirect();
    } else {
      onOriginRequest(request, redirect);
    }
    await request.response.close();
  });

  return servers;
}

/// The server started by [_startUploadServer].
final class _UploadServer {
  /// The `host:port` of the server.
  final String authority;

  /// The number of `PUT` requests that the server has received.
  int puts = 0;

  _UploadServer(this.authority);
}

/// Starts a server that a resumable upload can be sent to.
///
/// The server answers the request that starts the upload session with the URL
/// of a session on the same server. [onPut] writes the response to each `PUT`
/// request that is sent to that session.
///
/// The server is closed when the test ends.
Future<_UploadServer> _startUploadServer(
  void Function(HttpRequest request) onPut,
) async {
  final httpServer = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(httpServer.close);

  final server = _UploadServer(
    '${httpServer.address.address}:${httpServer.port}',
  );

  httpServer.listen((request) async {
    await request.drain<void>();
    if (request.method == 'POST') {
      request.response.headers.set(
        HttpHeaders.locationHeader,
        Uri.http(server.authority, '/upload/session').toString(),
      );
    } else {
      server.puts++;
      onPut(request);
    }
    await request.response.close();
  });

  return server;
}

void main() {
  const fastTransientRetry = ExponentialRetry(
    retryIf: isTransientError,
    initialDelay: Duration.zero,
    maxRetries: 3,
  );

  for (final statusCode in [301, 302, 303, 307, 308]) {
    group('HTTP $statusCode redirect', () {
      test('bucketMetadata does not follow redirect', () async {
        final servers = await _startServers(statusCode);

        final storage = Storage(
          projectId: 'test-project',
          apiEndpoint: servers.originAuthority,
          useAuthWithCustomEndpoint: false,
        );
        addTearDown(storage.close);

        await expectLater(
          () => storage.bucketMetadata('my-bucket', retry: fastTransientRetry),
          throwsA(
            isA<ServiceException>()
                .having((e) => e.statusCode, 'statusCode', statusCode)
                .having(
                  (e) => e.toString(),
                  'toString()',
                  isNot(contains(servers.targetUrl.toString())),
                ),
          ),
        );
        expect(servers.redirects, 1);
      });

      test('downloadObject does not follow redirect', () async {
        final servers = await _startServers(statusCode);

        final storage = Storage(
          projectId: 'test-project',
          apiEndpoint: servers.originAuthority,
          useAuthWithCustomEndpoint: false,
        );
        addTearDown(storage.close);

        await expectLater(
          () => storage.downloadObject(
            'my-bucket',
            'my-object',
            retry: fastTransientRetry,
          ),
          throwsA(
            isA<ServiceException>()
                .having((e) => e.statusCode, 'statusCode', statusCode)
                .having(
                  (e) => e.toString(),
                  'toString()',
                  isNot(contains(servers.targetUrl.toString())),
                ),
          ),
        );
        expect(servers.redirects, 1);
      });

      test('uploadObject does not follow redirect', () async {
        final servers = await _startServers(statusCode);

        final storage = Storage(
          projectId: 'test-project',
          apiEndpoint: servers.originAuthority,
          useAuthWithCustomEndpoint: false,
        );
        addTearDown(storage.close);

        await expectLater(
          () => storage.uploadObject(
            'my-bucket',
            'my-object',
            utf8.encode('secret payload'),
            retry: fastTransientRetry,
          ),
          throwsA(
            isA<ServiceException>()
                .having((e) => e.statusCode, 'statusCode', statusCode)
                .having(
                  (e) => e.toString(),
                  'toString()',
                  isNot(contains(servers.targetUrl.toString())),
                ),
          ),
        );
        expect(servers.redirects, 1);
      });

      test(
        'uploadObjectFromSink session start does not follow redirect',
        () async {
          final servers = await _startServers(statusCode);

          final storage = Storage(
            projectId: 'test-project',
            apiEndpoint: servers.originAuthority,
            useAuthWithCustomEndpoint: false,
          );
          addTearDown(storage.close);

          final sink = storage.uploadObjectFromSink(
            'my-bucket',
            'my-object',
            retry: fastTransientRetry,
          )..add(utf8.encode('secret payload'));

          await expectLater(
            sink.close,
            throwsA(
              isA<ServiceException>()
                  .having((e) => e.statusCode, 'statusCode', statusCode)
                  .having(
                    (e) => e.toString(),
                    'toString()',
                    isNot(contains(servers.targetUrl.toString())),
                  ),
            ),
          );
          expect(servers.redirects, 1);
        },
      );

      test('uploadObjectFromSink chunk PUT does not follow redirect', () async {
        final servers = await _startServers(
          statusCode,
          onOriginRequest: (request, redirect) {
            if (request.method == 'PUT') {
              // The request that uploads the chunk.
              redirect();
            } else {
              // The request that starts the upload session.
              request.response
                ..statusCode = HttpStatus.ok
                ..headers.set(
                  HttpHeaders.locationHeader,
                  request.requestedUri.resolve('/upload/session').toString(),
                );
            }
          },
        );

        final storage = Storage(
          projectId: 'test-project',
          apiEndpoint: servers.originAuthority,
          useAuthWithCustomEndpoint: false,
        );
        addTearDown(storage.close);

        final sink = storage.uploadObjectFromSink(
          'my-bucket',
          'my-object',
          retry: fastTransientRetry,
        )..add(utf8.encode('secret payload'));

        await expectLater(
          sink.close,
          throwsA(
            isA<ServiceException>()
                .having((e) => e.statusCode, 'statusCode', statusCode)
                .having(
                  (e) => e.toString(),
                  'toString()',
                  isNot(contains(servers.targetUrl.toString())),
                ),
          ),
        );
        expect(servers.redirects, 1);
      });

      test(
        'uploadObjectFromSink addStream chunk PUT does not follow redirect',
        () async {
          final servers = await _startServers(
            statusCode,
            onOriginRequest: (request, redirect) {
              if (request.method == 'PUT') {
                // The request that uploads the chunk.
                redirect();
              } else {
                // The request that starts the upload session.
                request.response
                  ..statusCode = HttpStatus.ok
                  ..headers.set(
                    HttpHeaders.locationHeader,
                    request.requestedUri.resolve('/upload/session').toString(),
                  );
              }
            },
          );

          final storage = Storage(
            projectId: 'test-project',
            apiEndpoint: servers.originAuthority,
            useAuthWithCustomEndpoint: false,
          );
          addTearDown(storage.close);

          final sink = storage.uploadObjectFromSink(
            'my-bucket',
            'my-object',
            retry: fastTransientRetry,
          );

          await expectLater(
            sink.addStream(Stream.value(Uint8List(256 * 1024))),
            throwsA(
              isA<ServiceException>()
                  .having((e) => e.statusCode, 'statusCode', statusCode)
                  .having(
                    (e) => e.toString(),
                    'toString()',
                    isNot(contains(servers.targetUrl.toString())),
                  ),
            ),
          );
          expect(servers.redirects, 1);
        },
      );

      test(
        'uploadObjectFromSink status check PUT does not follow redirect',
        () async {
          final servers = await _startServers(
            statusCode,
            onOriginRequest: (request, redirect) {
              if (request.headers.value('content-range') == 'bytes */*') {
                // The status check.
                redirect();
              } else if (request.method == 'PUT') {
                // The request that uploads the chunk. A transient failure makes
                // the retry perform a status check.
                request.response
                  ..statusCode = HttpStatus.serviceUnavailable
                  ..write('Try again');
              } else {
                // The request that starts the upload session.
                request.response
                  ..statusCode = HttpStatus.ok
                  ..headers.set(
                    HttpHeaders.locationHeader,
                    request.requestedUri.resolve('/upload/session').toString(),
                  );
              }
            },
          );

          final storage = Storage(
            projectId: 'test-project',
            apiEndpoint: servers.originAuthority,
            useAuthWithCustomEndpoint: false,
          );
          addTearDown(storage.close);

          final sink = storage.uploadObjectFromSink(
            'my-bucket',
            'my-object',
            retry: fastTransientRetry,
          )..add(utf8.encode('secret payload'));

          await expectLater(
            sink.close,
            throwsA(
              isA<ServiceException>()
                  .having((e) => e.statusCode, 'statusCode', statusCode)
                  .having(
                    (e) => e.toString(),
                    'toString()',
                    isNot(contains(servers.targetUrl.toString())),
                  ),
            ),
          );
          expect(servers.redirects, 1);
        },
      );
    });
  }

  test('resumable upload 308 with self-referencing Location completes without '
      'following redirect', () async {
    const chunkSize = 256 * 1024;
    final server = await _startUploadServer((request) {
      // A chunk that is not the last one does not include the object size.
      if (request.headers.value('content-range')!.endsWith('/*')) {
        request.response
          ..statusCode = HttpStatus.permanentRedirect
          ..headers.set(
            HttpHeaders.locationHeader,
            request.requestedUri.toString(),
          )
          ..headers.set(HttpHeaders.rangeHeader, 'bytes=0-${chunkSize - 1}');
      } else {
        request.response
          ..headers.contentType = ContentType.json
          ..write(jsonEncode({'bucket': 'my-bucket', 'name': 'my-object'}));
      }
    });

    final storage = Storage(
      projectId: 'test-project',
      apiEndpoint: server.authority,
      useAuthWithCustomEndpoint: false,
    );
    addTearDown(storage.close);

    final sink = storage.uploadObjectFromSink(
      'my-bucket',
      'my-object',
      retry: fastTransientRetry,
    );
    await sink.addStream(Stream.value(Uint8List(chunkSize + 10)));
    final metadata = await sink.close();

    expect(metadata.name, 'my-object');
    expect(server.puts, 2);
  });

  test(
    'resumable upload does not use a session URL on another origin',
    () async {
      // The origin server answers the request that starts the upload session
      // with a 200 and a `Location` header that points to the target server.
      final servers = await _startServers(HttpStatus.ok);

      final storage = Storage(
        projectId: 'test-project',
        apiEndpoint: servers.originAuthority,
        useAuthWithCustomEndpoint: false,
      );
      addTearDown(storage.close);

      final sink = storage.uploadObjectFromSink(
        'my-bucket',
        'my-object',
        retry: fastTransientRetry,
      )..add(utf8.encode('secret payload'));

      await expectLater(
        sink.close,
        throwsA(
          isA<ServiceException>().having(
            (e) => e.toString(),
            'toString()',
            isNot(contains(servers.targetUrl.toString())),
          ),
        ),
      );
      expect(servers.redirects, 1);
    },
  );

  test('resumable upload does not accept a 308 for an addStream chunk that '
      'has a Location on another origin', () async {
    const chunkSize = 256 * 1024;
    final servers = await _startServers(
      HttpStatus.permanentRedirect,
      onOriginRequest: (request, redirect) {
        if (request.method == 'PUT') {
          // The request that uploads the chunk. Without the `Location`
          // header, this response would mean that the chunk was uploaded.
          request.response.headers.set(
            HttpHeaders.rangeHeader,
            'bytes=0-${chunkSize - 1}',
          );
          redirect();
        } else {
          // The request that starts the upload session.
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.set(
              HttpHeaders.locationHeader,
              request.requestedUri.resolve('/upload/session').toString(),
            );
        }
      },
    );

    final storage = Storage(
      projectId: 'test-project',
      apiEndpoint: servers.originAuthority,
      useAuthWithCustomEndpoint: false,
    );
    addTearDown(storage.close);

    final sink = storage.uploadObjectFromSink(
      'my-bucket',
      'my-object',
      retry: fastTransientRetry,
    );

    await expectLater(
      sink.addStream(Stream.value(Uint8List(chunkSize))),
      throwsA(
        isA<ServiceException>()
            .having((e) => e.statusCode, 'statusCode', 308)
            .having(
              (e) => e.toString(),
              'toString()',
              isNot(contains(servers.targetUrl.toString())),
            ),
      ),
    );
    expect(servers.redirects, 1);
  });

  test('resumable upload does not accept a 308 for a final chunk that has a '
      'Location on another origin', () async {
    final servers = await _startServers(
      HttpStatus.permanentRedirect,
      onOriginRequest: (request, redirect) {
        if (request.method == 'PUT') {
          // The request that uploads the chunk. Without the `Location`
          // header, this response would mean that the first byte of the chunk
          // was uploaded.
          request.response.headers.set(HttpHeaders.rangeHeader, 'bytes=0-0');
          redirect();
        } else {
          // The request that starts the upload session.
          request.response
            ..statusCode = HttpStatus.ok
            ..headers.set(
              HttpHeaders.locationHeader,
              request.requestedUri.resolve('/upload/session').toString(),
            );
        }
      },
    );

    final storage = Storage(
      projectId: 'test-project',
      apiEndpoint: servers.originAuthority,
      useAuthWithCustomEndpoint: false,
    );
    addTearDown(storage.close);

    final sink = storage.uploadObjectFromSink(
      'my-bucket',
      'my-object',
      retry: fastTransientRetry,
    )..add(utf8.encode('secret payload'));

    await expectLater(
      sink.close,
      throwsA(
        isA<ServiceException>()
            .having((e) => e.statusCode, 'statusCode', 308)
            .having(
              (e) => e.toString(),
              'toString()',
              isNot(contains(servers.targetUrl.toString())),
            ),
      ),
    );
    expect(servers.redirects, 1);
  });

  test('resumable upload fails on a 308 without a Range header', () async {
    final server = await _startUploadServer(
      (request) => request.response.statusCode = HttpStatus.permanentRedirect,
    );

    final storage = Storage(
      projectId: 'test-project',
      apiEndpoint: server.authority,
      useAuthWithCustomEndpoint: false,
    );
    addTearDown(storage.close);

    final sink = storage.uploadObjectFromSink(
      'my-bucket',
      'my-object',
      retry: fastTransientRetry,
    )..add(utf8.encode('secret payload'));

    await expectLater(
      sink.close,
      throwsA(
        isA<ServiceException>().having((e) => e.statusCode, 'statusCode', 308),
      ),
    );
    expect(server.puts, 1);
  });

  test('resumable upload fails on a 308 without a Range header for an '
      'addStream chunk', () async {
    final server = await _startUploadServer(
      (request) => request.response.statusCode = HttpStatus.permanentRedirect,
    );

    final storage = Storage(
      projectId: 'test-project',
      apiEndpoint: server.authority,
      useAuthWithCustomEndpoint: false,
    );
    addTearDown(storage.close);

    final sink = storage.uploadObjectFromSink(
      'my-bucket',
      'my-object',
      retry: fastTransientRetry,
    );

    await expectLater(
      sink.addStream(Stream.value(Uint8List(256 * 1024))),
      throwsA(
        isA<ServiceException>().having((e) => e.statusCode, 'statusCode', 308),
      ),
    );
    expect(server.puts, 1);
  });

  test('resumable upload fails on a 308 that acknowledges no new '
      'bytes', () async {
    const chunkSize = 256 * 1024;
    // Acknowledge the first chunk and nothing after it.
    final server = await _startUploadServer(
      (request) => request.response
        ..statusCode = HttpStatus.permanentRedirect
        ..headers.set(HttpHeaders.rangeHeader, 'bytes=0-${chunkSize - 1}'),
    );

    final storage = Storage(
      projectId: 'test-project',
      apiEndpoint: server.authority,
      useAuthWithCustomEndpoint: false,
    );
    addTearDown(storage.close);

    final sink = storage.uploadObjectFromSink(
      'my-bucket',
      'my-object',
      retry: fastTransientRetry,
    );

    await expectLater(
      sink.addStream(
        Stream.fromIterable([Uint8List(chunkSize), Uint8List(chunkSize)]),
      ),
      throwsA(
        isA<ServiceException>().having((e) => e.statusCode, 'statusCode', 308),
      ),
    );
    expect(server.puts, 2);
  });

  test('resumable upload fails on a 308 for a final request with no '
      'data', () async {
    final server = await _startUploadServer(
      (request) => request.response.statusCode = HttpStatus.permanentRedirect,
    );

    final storage = Storage(
      projectId: 'test-project',
      apiEndpoint: server.authority,
      useAuthWithCustomEndpoint: false,
    );
    addTearDown(storage.close);

    // Closing a sink that has no data sends a single request that completes
    // the upload of a zero-length object.
    final sink = storage.uploadObjectFromSink(
      'my-bucket',
      'my-object',
      retry: fastTransientRetry,
    );

    await expectLater(
      sink.close,
      throwsA(
        isA<ServiceException>().having((e) => e.statusCode, 'statusCode', 308),
      ),
    );
    expect(server.puts, 1);
  });

  test('resumable upload fails on a 308 for a final request with no data '
      'after a full chunk', () async {
    const chunkSize = 256 * 1024;
    // Acknowledge the chunk, and answer the request that completes the upload
    // in the same way.
    final server = await _startUploadServer(
      (request) => request.response
        ..statusCode = HttpStatus.permanentRedirect
        ..headers.set(HttpHeaders.rangeHeader, 'bytes=0-${chunkSize - 1}'),
    );

    final storage = Storage(
      projectId: 'test-project',
      apiEndpoint: server.authority,
      useAuthWithCustomEndpoint: false,
    );
    addTearDown(storage.close);

    final sink = storage.uploadObjectFromSink(
      'my-bucket',
      'my-object',
      retry: fastTransientRetry,
    );
    await sink.addStream(Stream.value(Uint8List(chunkSize)));

    await expectLater(
      sink.close,
      throwsA(
        isA<ServiceException>().having((e) => e.statusCode, 'statusCode', 308),
      ),
    );
    expect(server.puts, 2);
  });

  test('resumable upload fails on a 308 for a final request whose data is '
      'acknowledged', () async {
    final data = utf8.encode('secret payload');
    final server = await _startUploadServer(
      (request) => request.response
        ..statusCode = HttpStatus.permanentRedirect
        ..headers.set(HttpHeaders.rangeHeader, 'bytes=0-${data.length - 1}'),
    );

    final storage = Storage(
      projectId: 'test-project',
      apiEndpoint: server.authority,
      useAuthWithCustomEndpoint: false,
    );
    addTearDown(storage.close);

    final sink = storage.uploadObjectFromSink(
      'my-bucket',
      'my-object',
      retry: fastTransientRetry,
    )..add(data);

    await expectLater(
      sink.close,
      throwsA(
        isA<ServiceException>().having((e) => e.statusCode, 'statusCode', 308),
      ),
    );
    expect(server.puts, 1);
  });
}
