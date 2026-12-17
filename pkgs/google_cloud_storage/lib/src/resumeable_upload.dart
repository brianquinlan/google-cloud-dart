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

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:convert/convert.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:google_cloud_rpc/exceptions.dart';
import 'package:google_cloud_rpc/retry.dart';
import 'package:http/http.dart' as http;
import 'package:meta/meta.dart';

import 'crc32c.dart';
import 'object_metadata.dart';
import 'object_metadata_json.dart';

// Upload chunk sizes must be a multiple of 256KiB.
//
// See https://docs.cloud.google.com/storage/docs/performing-resumable-uploads#chunked-upload
const _minWriteSize = 256 * 1024;

int _largestWriteSize(int number) => (number ~/ _minWriteSize) * _minWriteSize;

/// The upper bound of the range header. For example, if the range header is
/// "bytes=0-255", the upper bound is `256`.
///
/// From https://docs.cloud.google.com/storage/docs/performing-resumable-uploads#chunked-upload
///
/// > Repeat the above steps for each remaining chunk of data that you want
/// > to upload, using the upper value contained in the Range header of each
/// > response to determine where to start each successive chunk; you should
/// > not assume that the server received all bytes sent in any given request.
int? _parseRange(String? rangeHeader) {
  if (rangeHeader == null) return null;
  final match = RegExp(r'bytes=0-(\d+)').firstMatch(rangeHeader);
  if (match?.group(1) case final group?) {
    return int.parse(group) + 1;
  }
  return null;
}

/// The URL in the `Location` header of [response], or `null` if [response] has
/// no `Location` header.
///
/// Throws a [ServiceException] if the header is empty, is not a valid URL, has
/// user information, or does not have the same scheme, host and port as
/// [requestUrl], which is the URL of the request that [response] answers.
///
/// [response] is not trusted to come from Google Cloud Storage. For example, a
/// proxy or the server at a custom `apiEndpoint` could have sent it. The
/// requests of a resumable upload carry credentials and the object data, so
/// they are only sent to the origin that the upload session was started at.
///
/// A 308 response is checked as well as the response that starts the upload
/// session. Google Cloud Storage uses 308 to mean "Resume Incomplete", but a
/// server between the client and Google Cloud Storage can use 308 to mean
/// "Permanent Redirect".
Uri? _checkLocation(http.Response response, Uri requestUrl) {
  final location = response.headers['location'];
  if (location == null) return null;

  // An empty reference would resolve to [requestUrl] itself.
  final reference = location.trim().isEmpty ? null : Uri.tryParse(location);

  // A `Location` header can be a relative reference, which is resolved against
  // the URL of the request.
  //
  // See https://www.rfc-editor.org/rfc/rfc9110.html#section-10.2.2
  final url = reference == null ? null : requestUrl.resolveUri(reference);

  // RFC 9110 says to treat user information in a URL from an untrusted source
  // as an error.
  //
  // See https://www.rfc-editor.org/rfc/rfc9110.html#section-4.2.4
  if (url == null ||
      url.userInfo.isNotEmpty ||
      url.scheme != requestUrl.scheme ||
      url.host != requestUrl.host ||
      url.port != requestUrl.port) {
    // The message does not include the header or the body of the response,
    // which could contain the URL of another server.
    throw ServiceException(
      'the Location header of the response is invalid or has a different '
      'origin than the request',
      statusCode: response.statusCode,
    );
  }
  return url;
}

/// A sink that can be used to upload an object using a resumable upload.
class ResumableUploadSink implements StreamSink<List<int>> {
  bool _isClosing = false;
  bool _isAddStream = false;
  final _closedCompleter = Completer<ObjectMetadata>();
  final FutureOr<http.Client> _client;

  // The URL of the request that starts the upload session.
  final Uri _startUrl;
  final RetryRunner _retry;
  final FutureOr<Map<String, String>>? _headers;

  /// The metadata of the uploaded object.
  ///
  /// This will be `null` until the [close] or [done] future is complete.
  ObjectMetadata? get metadata => _metadata;
  ObjectMetadata? _metadata;

  // An HTTP response that will contain the "Location" header used to upload
  // data to. There are two types of requests that will return the correct
  // "Location" header:
  // 1. The initial POST request to initiate the resumable upload:
  //    https://docs.cloud.google.com/storage/docs/performing-resumable-uploads#initiate-session
  // 2. A status check request:
  //    https://docs.cloud.google.com/storage/docs/performing-resumable-uploads#check-status
  final Future<http.Response> _locationResponse;
  final Crc32c _crc32c = Crc32c();
  final _md5Accumulator = AccumulatorSink<crypto.Digest>();
  late final _md5Sink = crypto.md5.startChunkedConversion(_md5Accumulator);

  // The next byte position expected by Google Cloud Storage.
  int _nextExpectedByte = 0;
  final BytesBuilder _buffer = BytesBuilder();

  Future<Uri> get _sessionUri async {
    final response = await _locationResponse;
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw ServiceException.fromHttpResponse(response, response.body);
    }
    final sessionUri = _checkLocation(response, _startUrl);
    if (sessionUri == null) {
      throw ServiceException(
        'the response that started the upload session has no Location header',
        statusCode: response.statusCode,
      );
    }
    return sessionUri;
  }

  void _addToBuffer(List<int> data) {
    if (data.isEmpty) return;
    _crc32c.update(data);
    _md5Sink.add(data);
    _buffer.add(data);
  }

  Future<http.Response> _uploadChunk(
    Uint8List chunk,
    bool isLast, // Whether this is the final chunk to upload.
    String? hashHeader,
  ) async {
    final sessionUri = await _sessionUri;
    final client = await _client;
    final resolvedHeaders = await _headers;

    var loopExpectedByte = _nextExpectedByte;
    var needsStatusCheck = false;

    return await _retry.run(() async {
      if (needsStatusCheck) {
        // From https://docs.cloud.google.com/storage/docs/performing-resumable-uploads#resume-upload
        // > If an upload request is terminated before receiving a response,
        // > or if you receive a 503 or 500 response, then you need to resume
        // > the interrupted upload from where it left off.
        //
        // See https://docs.cloud.google.com/storage/docs/performing-resumable-uploads#status-check
        final statusRequest = http.Request('PUT', sessionUri)
          ..followRedirects = false
          ..headers.addAll({'Content-Range': 'bytes */*', ...?resolvedHeaders});
        final statusRes = await http.Response.fromStream(
          await client.send(statusRequest),
        );
        if (statusRes.statusCode == 200 || statusRes.statusCode == 201) {
          return statusRes;
        } else if (statusRes.statusCode == 308) {
          _checkLocation(statusRes, sessionUri);
          loopExpectedByte = _parseRange(statusRes.headers['range']) ?? 0;
        } else {
          throw ServiceException.fromHttpResponse(statusRes, statusRes.body);
        }
      }
      needsStatusCheck = true;

      while (true) {
        if (loopExpectedByte < _nextExpectedByte) {
          throw StateError(
            'The server has acknowledged fewer bytes ($loopExpectedByte) '
            'than previously acknowledged ($_nextExpectedByte).',
          );
        }

        final newBytesAcked = (loopExpectedByte - _nextExpectedByte).clamp(
          0,
          chunk.length,
        );
        var remainingBytes = chunk.length - newBytesAcked;
        var startOffset = newBytesAcked;

        if (!isLast && remainingBytes % _minWriteSize != 0) {
          // Upload chunk sizes must be a multiple of 256KiB.
          // If the server acknowledged a non-multiple of 256KiB, we extend the
          // range backwards to include already acknowledged bytes to make the
          // request size a multiple of 256KiB.
          //
          // For example, if we sent 524288-1310720 and the server
          // acknowledged up to 1000000, then we would resend:
          //
          // newBytesAcked = 1000000 - 524288 = 475712
          // remainingBytes = 786432 - 475712 = 310720
          // blocks = (310720 / 262144).ceil() = 2
          // remainingBytes = 2 * 262144 = 524288
          // startOffset = 786432 - 524288 = 262144
          // startByte = 524288 + 262144 = 786432
          // newEnd = 786432 + 524288 = 1310720 (the same as it was before)
          final blocks = (remainingBytes / _minWriteSize).ceil();
          remainingBytes = blocks * _minWriteSize;
          startOffset = chunk.length - remainingBytes;
        }

        final startByte = _nextExpectedByte + startOffset;
        final newEnd = startByte + remainingBytes;

        final range = remainingBytes == 0 ? '*' : '$startByte-${newEnd - 1}';
        final size = isLast ? '$newEnd' : '*';
        final contentRange = 'bytes $range/$size';

        if (hashHeader != null) {
          assert(isLast);
        }
        final headers = {
          'Content-Range': contentRange,
          'x-goog-hash': ?hashHeader,
          ...?resolvedHeaders,
        };

        final body = remainingBytes == 0
            ? const <int>[]
            : Uint8List.sublistView(chunk, startOffset);

        final chunkRequest = http.Request('PUT', sessionUri)
          ..followRedirects = false
          ..headers.addAll(headers)
          ..bodyBytes = body;
        final res = await http.Response.fromStream(
          await client.send(chunkRequest),
        );

        if (res.statusCode == 308) {
          _checkLocation(res, sessionUri);
          // A 308 response without a `Range` header means that Google Cloud
          // Storage has not persisted any bytes.
          //
          // See https://docs.cloud.google.com/storage/docs/performing-resumable-uploads#status-check
          final acknowledged = _parseRange(res.headers['range']) ?? 0;
          if (acknowledged > newEnd) {
            throw StateError(
              'Server acknowledged more bytes ($acknowledged) than sent '
              '($newEnd).',
            );
          }
          if (acknowledged == newEnd) {
            if (!isLast) return res;
            // The request completes the upload, so the response to it should
            // be the metadata of the object.
            throw ServiceException(
              'the server acknowledged every byte but did not complete the '
              'upload',
              statusCode: res.statusCode,
            );
          }
          if (acknowledged <= loopExpectedByte) {
            // Sending the same bytes again would loop for as long as the
            // server gives the same answer.
            throw ServiceException(
              'the server did not acknowledge any new bytes',
              statusCode: res.statusCode,
            );
          }
          loopExpectedByte = acknowledged;
        } else if (res.statusCode >= 200 && res.statusCode < 300) {
          return res;
        } else {
          throw ServiceException.fromHttpResponse(res, res.body);
        }
      }
    });
  }

  Future<void> _flush() async {
    final flushPoint = _largestWriteSize(_buffer.length);
    if (flushPoint == 0) return;

    final allBytes = _buffer.takeBytes();
    final flushData = Uint8List.sublistView(allBytes, 0, flushPoint);
    final remaining = Uint8List.sublistView(allBytes, flushPoint);
    _buffer.add(remaining);

    await _uploadChunk(flushData, false, null);
    _nextExpectedByte += flushPoint;
  }

  ResumableUploadSink._(
    this._client,
    this._startUrl,
    this._locationResponse,
    this._retry, {
    FutureOr<Map<String, String>>? headers,
  }) : _headers = headers;

  @override
  void add(List<int> event) {
    if (_isClosing || _closedCompleter.isCompleted) {
      throw StateError('ResumableUploadSink is already closed');
    }
    if (_isAddStream) {
      throw StateError('ResumableUploadSink is already bound to a stream');
    }

    _addToBuffer(event);
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) {
    throw UnsupportedError('ResumableUpload does not support addError');
  }

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    if (_isClosing || _closedCompleter.isCompleted) {
      throw StateError('ResumableUploadSink is already closed');
    }
    if (_isAddStream) {
      throw StateError('ResumableUploadSink is already bound to a stream');
    }

    _isAddStream = true;
    try {
      await for (final chunk in stream) {
        _addToBuffer(chunk);
        await _flush();
      }
    } finally {
      _isAddStream = false;
    }
  }

  @override
  Future<ObjectMetadata> close() async {
    if (_isClosing || _closedCompleter.isCompleted) {
      return _closedCompleter.future;
    }
    if (_isAddStream) {
      throw StateError('ResumableUploadSink is bound to a stream');
    }
    _isClosing = true;

    try {
      _md5Sink.close();
      final calculatedCrc32c = _crc32c.toBase64();
      final calculatedMd5Hash = base64Encode(
        _md5Accumulator.events.single.bytes,
      );

      final response = await _uploadChunk(
        _buffer.takeBytes(),
        true,
        'crc32c=$calculatedCrc32c,md5=$calculatedMd5Hash',
      );

      final md = objectMetadataFromJson(
        jsonDecode(response.body) as Map<String, dynamic>,
      );
      _metadata = md;
      _closedCompleter.complete(md);
      return md;
    } finally {
      _isClosing = false;
    }
  }

  @override
  Future<ObjectMetadata> get done => _closedCompleter.future;
}

/// Upload an object using a [Sink].
///
/// [startRetry] retries the request that starts the upload session. Retrying
/// it is only safe if the upload is idempotent (i.e. if `ifGenerationMatch`
/// is set), so callers should pass [noRetry] otherwise.
///
/// [chunkRetry] retries uploading the data. That is always safe, because the
/// upload resumes from the last byte that the server acknowledged.
@internal
ResumableUploadSink uploadFileStream(
  FutureOr<http.Client> client,
  Uri url, {
  ObjectMetadata? metadata,
  FutureOr<Map<String, String>>? headers,
  required RetryRunner startRetry,
  required RetryRunner chunkRetry,
}) {
  final md = switch (metadata) {
    ObjectMetadata(contentType: _?) => metadata,
    ObjectMetadata() => metadata.copyWith(
      contentType: 'application/octet-stream',
    ),
    null => ObjectMetadata(contentType: 'application/octet-stream'),
  };

  final metadataJson = objectMetadataToJson(md);

  final body = jsonEncode(metadataJson);

  final response = startRetry.run(() async {
    final resolvedClient = await client;
    final resolvedHeaders = await headers;
    final request = http.Request('POST', url)
      ..followRedirects = false
      ..headers.addAll({
        'Content-Type': 'application/json',
        ...?resolvedHeaders,
      })
      ..body = body;
    final res = await http.Response.fromStream(
      await resolvedClient.send(request),
    );
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw ServiceException.fromHttpResponse(res, res.body);
    }
    return res;
  });

  return ResumableUploadSink._(
    client,
    url,
    response,
    chunkRetry,
    headers: headers,
  );
}
