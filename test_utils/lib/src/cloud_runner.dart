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

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'cloud.dart';
import 'random.dart';

const _dockerTemplate = '''
FROM debian:stable-slim

WORKDIR /app

# Copy the server
COPY server /app/server

# Start server.
EXPOSE 8080
CMD ["/app/server"]
''';

/// The absolute path of the repository on the local file system.
String get _repoRoot {
  var dir = Directory.current.absolute;
  while (true) {
    if (File(p.join(dir.path, 'librarian.yaml')).existsSync()) return dir.path;

    final parent = dir.parent;
    if (parent.path == dir.path) break;
    dir = parent;
  }
  throw StateError(
    'Could not find repository root starting from ${Directory.current.path}',
  );
}

/// Runs Dart programs using Google Cloud Run.
class CloudRunner {
  final String _dartPath;
  final String serviceName;
  Uri? _serverUri;
  Directory? _tempDir;
  String? _projectId;
  Process? _activeProcess;
  bool _started = false;
  bool _deployStarted = false;
  bool _stopped = false;
  Future<void>? _stopFuture;

  /// Creates a runner for the Dart program at [dartPath].
  ///
  /// [dartPath] must be a path, relative to the workspace root, to a Dart
  /// program. For example, `'pkgs/google_cloud_shelf/test/e2e_server.dart'`.
  factory CloudRunner(String dartPath) {
    final now = DateTime.now();
    return CloudRunner._(
      dartPath,
      'cloud-runner-${now.year}-${now.month}-${now.day}-'
      '${randomAlphaNumString(10)}',
    );
  }

  CloudRunner._(this._dartPath, this.serviceName);

  /// The URL of the running Google Cloud Run service.
  ///
  /// Throws [StateError] if [start] has not completed.
  Uri get serverUri =>
      _serverUri ?? (throw StateError('CloudRunner has not been started.'));

  /// Compiles and deploys the Dart program to Google Cloud Run.
  Future<void> start() async {
    if (_started) throw StateError('CloudRunner has already been started.');
    if (_stopped) throw StateError('CloudRunner has already been stopped.');
    _started = true;

    try {
      final project = _projectId = projectId;
      final sourcePath = p.join(_repoRoot, _dartPath);
      final dir = _tempDir = Directory.systemTemp.createTempSync(
        'cloud_runner_',
      );
      final serverPath = p.join(dir.absolute.path, 'server');
      final dockerPath = p.join(dir.absolute.path, 'Dockerfile');

      final compile = await _runProcess('dart', [
        'compile',
        'exe',
        '--target-os=linux',
        '--target-arch=x64',
        '--output=$serverPath',
        sourcePath,
      ]);
      if (compile == null) return;
      if (compile.exitCode != 0) {
        throw StateError(
          'Failed to compile server:\n'
          'STDOUT:\n${compile.stdout}\n'
          'STDERR:\n${compile.stderr}',
        );
      }

      await File(dockerPath).writeAsString(_dockerTemplate);
      if (_stopped) return;

      // Start a server using the gcloud command.
      final deploy = await _runProcess('gcloud', [
        'run',
        'deploy',
        if (isTestProject) ...['--build-service-account', serviceAccount],
        serviceName,
        '--source',
        dir.absolute.path,
        '--region',
        'us-central1',
        '--allow-unauthenticated',
        '--quiet',
        '--project',
        project,
      ], onStart: () => _deployStarted = true);
      if (deploy == null) return;
      if (deploy.exitCode != 0) {
        throw StateError(
          'Failed to deploy service to Cloud Run:\n'
          'STDOUT:\n${deploy.stdout}\n'
          'STDERR:\n${deploy.stderr}',
        );
      }

      final describe = await _runProcess('gcloud', [
        'run',
        'services',
        'describe',
        serviceName,
        '--region',
        'us-central1',
        '--format',
        'value(status.url)',
        '--project',
        project,
      ]);
      if (describe == null) return;
      if (describe.exitCode != 0) {
        throw StateError(
          'Failed to get Cloud Run service URL:\n'
          'STDOUT:\n${describe.stdout}\n'
          'STDERR:\n${describe.stderr}',
        );
      }

      _serverUri = Uri.parse(describe.stdout.trim());
    } on Exception {
      if (_stopped) return;
      await stop();
      rethrow;
    } on Object {
      await stop();
      rethrow;
    }
  }

  Future<({int exitCode, String stdout, String stderr})?> _runProcess(
    String executable,
    List<String> arguments, {
    void Function()? onStart,
  }) async {
    if (_stopped) return null;
    final process = await Process.start(executable, arguments);
    if (_stopped) {
      process.kill();
      await (
        process.exitCode,
        process.stdout.drain<void>(),
        process.stderr.drain<void>(),
      ).wait;
      return null;
    }
    onStart?.call();
    _activeProcess = process;
    try {
      final (exitCode, stdout, stderr) = await (
        process.exitCode,
        process.stdout
            .transform(const Utf8Decoder(allowMalformed: true))
            .join(),
        process.stderr
            .transform(const Utf8Decoder(allowMalformed: true))
            .join(),
      ).wait;
      if (_stopped) return null;
      return (exitCode: exitCode, stdout: stdout, stderr: stderr);
    } finally {
      if (identical(_activeProcess, process)) {
        _activeProcess = null;
      }
    }
  }

  /// Gets OIDC ID token required to access [serverUri].
  Future<String?> get idToken async {
    final result = await Process.run('gcloud', [
      'auth',
      'print-identity-token',
      '--audiences=$serverUri',
    ]);
    if (result.exitCode == 0) {
      return result.stdout.toString().trim();
    } else {
      throw StateError(
        'Failed to get Cloud Run service URL:\n'
        'STDOUT:\n${result.stdout}\n'
        'STDERR:\n${result.stderr}',
      );
    }
  }

  /// Authentication headers required to access [serverUri].
  Future<Map<String, String>> headers() async {
    if (isTestProject) {
      return {'Authorization': 'Bearer ${await idToken}'};
    }
    return {};
  }

  /// Terminates the Google Cloud Run service and removes temporary files.
  ///
  /// Safe to call multiple times, or if [start] failed or timed out.
  Future<void> stop() => _stopFuture ??= _stop();

  Future<void> _stop() async {
    _stopped = true;
    try {
      final process = _activeProcess;
      if (process != null) {
        process.kill();
        await process.exitCode.timeout(
          const Duration(seconds: 5),
          onTimeout: () {
            process.kill(ProcessSignal.sigkill);
            return -1;
          },
        );
      }
      if (_deployStarted) {
        // Ignore non-zero exit codes (e.g. NOT_FOUND if deployment stopped
        // before creating the service).
        await Process.run('gcloud', [
          'run',
          'services',
          'delete',
          serviceName,
          '--region',
          'us-central1',
          '--quiet',
          '--project',
          _projectId!,
        ]);
      }
    } finally {
      final dir = _tempDir;
      if (dir != null) {
        try {
          await dir.delete(recursive: true);
        } on PathNotFoundException {
          // Already deleted.
        }
      }
    }
  }
}
