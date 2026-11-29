import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:langshenagent/kernel/antigravity/agy_accounts_store.dart';
import 'package:langshenagent/kernel/antigravity/agy_runtime_io.dart';

void main() {
  test('imports cockpit-tools JSON, deduplicates, switches, and exports', () {
    final dir = Directory.systemTemp.createTempSync('agy_accounts_test_');
    addTearDown(() => dir.deleteSync(recursive: true));

    final store = AgyAccountStore(dir.path);

    // Cockpit Tools OldToolAccount list export format.
    final cockpitJson = jsonEncode([
      {
        'email': 'alice@gmail.com',
        'name': 'Alice',
        'token': {
          'access_token': 'acc-1',
          'refresh_token': '1//refresh-alice',
          'expires_in': 3600,
          'expiry_timestamp': 1800000000,
          'token_type': 'Bearer',
          'email': 'alice@gmail.com',
          'project_id': 'proj-alice',
        },
      },
      {
        'email': 'bob@gmail.com',
        'token': {
          'access_token': 'acc-2',
          'refresh_token': '1//refresh-bob',
          'expires_in': 3600,
          'expiry_timestamp': 1800000000,
          'token_type': 'Bearer',
        },
      },
    ]);

    expect(store.importJson(cockpitJson), 2);
    expect(store.accounts.length, 2);
    expect(store.activeAccount?.email, 'alice@gmail.com');

    // Exact agy CLI file-token path & schema written for seamless auth.
    final agyTokenFile = File(store.agyTokenFileFor(store.activeId));
    expect(agyTokenFile.existsSync(), isTrue);
    final agyTokenJson =
        jsonDecode(agyTokenFile.readAsStringSync()) as Map<String, Object?>;
    expect(agyTokenJson['auth_method'], 'consumer');
    final tokenBody = agyTokenJson['token'] as Map<String, Object?>;
    expect(tokenBody['refresh_token'], '1//refresh-alice');
    expect(tokenBody['access_token'], 'acc-1');
    expect(tokenBody['token_type'], 'Bearer');

    // Re-importing same email updates in place instead of duplicating.
    expect(
      store.importJson(
        jsonEncode({
          'accounts': {
            'alice@gmail.com': {
              'email': 'alice@gmail.com',
              'refreshToken': '1//refresh-alice-v2',
            },
          },
        }),
      ),
      1,
    );
    expect(store.accounts.length, 2);
    expect(store.accounts.first.refreshToken, '1//refresh-alice-v2');

    // Switch to Bob and verify isolated home directory changes.
    final aliceHome = store.activeHome;
    final bob = store.accounts.last;
    expect(store.select(bob.id), isTrue);
    expect(store.activeId, bob.id);
    expect(store.activeHome, isNot(aliceHome));

    // Reload from disk preserves active selection and slots.
    final reloaded = AgyAccountStore(dir.path);
    expect(reloaded.accounts.length, 2);
    expect(reloaded.activeId, bob.id);

    // Export is valid JSON array containing both accounts.
    final exported = jsonDecode(reloaded.exportJson()) as List;
    expect(exported.length, 2);

    // Removing active account falls back to remaining slot.
    reloaded.remove(bob.id);
    expect(reloaded.accounts.length, 1);
    expect(reloaded.activeAccount?.email, 'alice@gmail.com');

    // Deleting the last account keeps index.json so legacy home is not resurrected.
    reloaded.remove(reloaded.accounts.single.id);
    expect(reloaded.accounts, isEmpty);
    expect(reloaded.hasIndex, isTrue);
  });

  test('persists autoRefreshMinutes across store reload', () {
    final dir = Directory.systemTemp.createTempSync('agy_autorefresh_test_');
    addTearDown(() => dir.deleteSync(recursive: true));

    final store = AgyAccountStore(dir.path);
    expect(store.autoRefreshMinutes, 0);
    store.autoRefreshMinutes = 15;
    expect(store.autoRefreshMinutes, 15);

    final reloaded = AgyAccountStore(dir.path);
    expect(reloaded.autoRefreshMinutes, 15);
  });

  test('parses retrieveUserQuotaSummary into Gemini/Claude 5h & weekly tiles', () {
    final summary = <String, Object?>{
      'groups': [
        {
          'displayName': 'Gemini Models',
          'buckets': [
            {
              'bucketId': 'gemini-weekly',
              'window': 'weekly',
              'resetTime': '2026-12-04T15:05:30Z',
              'remainingFraction': 0.62366974,
            },
            {
              'bucketId': 'gemini-5h',
              'window': '5h',
              'resetTime': '2026-11-29T10:42:04Z',
              'remainingFraction': 0.7746811,
            },
          ],
        },
        {
          'displayName': 'Claude and GPT models',
          'buckets': [
            {
              'bucketId': '3p-weekly',
              'window': 'weekly',
              'remainingFraction': 1,
            },
            {
              'bucketId': '3p-5h',
              'window': '5h',
              'remainingFraction': 0.85,
            },
          ],
        },
      ],
    };

    final tiles = LocalAgyRuntime.parseQuotaSummaryTiles(summary);
    expect(tiles.map((t) => t.label).toList(), [
      'Gemini · 5h',
      'Gemini · 周额度',
      'Claude · 5h',
      'Claude · 周额度',
    ]);
    expect(tiles.map((t) => t.percentage).toList(), [77, 62, 85, 100]);
    expect(tiles[0].resetsAt, DateTime.utc(2026, 11, 29, 10, 42, 4));
    expect(tiles[1].resetsAt, DateTime.utc(2026, 12, 4, 15, 5, 30));
  });
}
