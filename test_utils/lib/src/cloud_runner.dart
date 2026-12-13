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
  Directory? _tempDir;
  Uri? _serverUri;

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
  ///
  /// [stop] must be called even if the deployment fails.
  Future<void> start() async {
    // Read before creating anything so that a missing project or repository
    // root leaves nothing for [stop] to clean up.
    final project = projectId;
    final sourcePath = p.join(_repoRoot, _dartPath);

    final dir = _tempDir = Directory.systemTemp.createTempSync('cloud_runner_');
    final serverPath = p.join(dir.absolute.path, 'server');
    final dockerPath = p.join(dir.absolute.path, 'Dockerfile');

    final compile = await Process.run('dart', [
      'compile',
      'exe',
      '--target-os=linux',
      '--target-arch=x64',
      '--output=$serverPath',
      sourcePath,
    ]);
    if (compile.exitCode != 0) {
      throw StateError(
        'Failed to compile server:\n'
        'STDOUT:\n${compile.stdout}\n'
        'STDERR:\n${compile.stderr}',
      );
    }

    await File(dockerPath).writeAsString(_dockerTemplate);

    // Start a server using the gcloud command.
    final deploy = await Process.run('gcloud', [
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
    ]);
    if (deploy.exitCode != 0) {
      throw StateError(
        'Failed to deploy service to Cloud Run:\n'
        'STDOUT:\n${deploy.stdout}\n'
        'STDERR:\n${deploy.stderr}',
      );
    }

    final describe = await Process.run('gcloud', [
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
    if (describe.exitCode != 0) {
      throw StateError(
        'Failed to get Cloud Run service URL:\n'
        'STDOUT:\n${describe.stdout}\n'
        'STDERR:\n${describe.stderr}',
      );
    }

    _serverUri = Uri.parse(describe.stdout.toString().trim());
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

  /// Deletes the Google Cloud Run service and the temporary files.
  ///
  /// Can be called even if [start] failed.
  Future<void> stop() async {
    final dir = _tempDir;
    // [start] failed before creating anything.
    if (dir == null) return;

    // Deleted first so that a failure to run `gcloud` does not leave the
    // directory behind.
    await dir.delete(recursive: true);

    // The exit code is not checked because the service does not exist if
    // [start] failed before deploying.
    await Process.run('gcloud', [
      'run',
      'services',
      'delete',
      serviceName,
      '--region',
      'us-central1',
      '--quiet',
      '--project',
      projectId,
    ]);
  }
}
