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

import 'package:google_cloud_auth/google_cloud_auth.dart';
import 'package:test/test.dart';

final class FakeGoogleCredentials extends GoogleCredentials {
  final accessTokenCalls = <({bool forceRefresh})>[];

  FakeGoogleCredentials({super.quotaProjectId});

  @override
  Future<String> accessToken({bool forceRefresh = false}) async {
    accessTokenCalls.add((forceRefresh: forceRefresh));
    return 'abc123';
  }
}

void main() {
  group('GoogleCredentials', () {
    test('requestMetadata without quotaProjectId', () async {
      final creds = FakeGoogleCredentials();
      expect(creds.quotaProjectId, isNull);
      expect(await creds.requestMetadata(), {
        'authorization': ['Bearer abc123'],
      });
      expect(creds.accessTokenCalls, [(forceRefresh: false)]);
    });

    test('requestMetadata with quotaProjectId', () async {
      final creds = FakeGoogleCredentials(quotaProjectId: 'my-quota-project');
      expect(creds.quotaProjectId, 'my-quota-project');
      expect(await creds.requestMetadata(), {
        'authorization': ['Bearer abc123'],
        'x-goog-user-project': ['my-quota-project'],
      });
      expect(creds.accessTokenCalls, [(forceRefresh: false)]);
    });

    test('requestMetadata forwards forceRefresh', () async {
      final creds = FakeGoogleCredentials(quotaProjectId: 'my-quota-project');
      expect(await creds.requestMetadata(forceRefresh: true), {
        'authorization': ['Bearer abc123'],
        'x-goog-user-project': ['my-quota-project'],
      });
      expect(creds.accessTokenCalls, [(forceRefresh: true)]);
    });

    test('normalizes empty quotaProjectId to null', () async {
      final creds = FakeGoogleCredentials(quotaProjectId: '');
      expect(creds.quotaProjectId, isNull);
      expect(await creds.requestMetadata(), {
        'authorization': ['Bearer abc123'],
      });
    });
  });
}
