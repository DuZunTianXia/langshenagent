import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:langshenagent/kernel/codebuddy/codebuddy_accounts.dart';
import 'package:langshenagent/kernel/codebuddy/codebuddy_auto_checkin.dart';
import 'package:langshenagent/kernel/codebuddy/codebuddy_checkin.dart';
import 'package:langshenagent/kernel/codebuddy/codebuddy_checkin_io.dart';
import 'package:langshenagent/kernel/codebuddy/codebuddy_quota_io.dart';
import 'package:langshenagent/models/model_provider.dart';
import 'package:langshenagent/models/model_providers.dart';
import 'package:langshenagent/settings/pages/account_card_widgets.dart';
import 'package:langshenagent/settings/pages/codebuddy_page.dart';

void main() {
  test(
    'CodeBuddyAccountsStore isolates HOME, manages models, proxy, and JSON import',
    () {
      final store = CodeBuddyAccountsStore(persist: false);
      store.setGlobalProxy('http://127.0.0.1:7890');
      store.setModels([
        const CodeBuddyModelEntry(id: 'glm-5.3-flash', name: 'GLM-5.3-Flash'),
        const CodeBuddyModelEntry(id: 'hy4-preview', name: 'Hy4 preview'),
      ]);
      store.toggleModel('hy4-preview', false);
      expect(store.enabledModels.map((m) => m.id), ['glm-5.3-flash']);

      final first = store.importJson('''
      [
        {
          "uid": "u-100",
          "nickname": "Alice",
          "email": "alice@example.com",
          "access_token": "tok-1",
          "variant": "cn"
        },
        {
          "uid": "u-bad",
          "nickname": "NoToken"
        }
      ]
      ''');

      expect(first.imported, 1);
      expect(first.skipped, 1);
      expect(store.accounts.length, 1);

      final env = store.envForActiveAccount();
      expect(env['CODEBUDDY_AUTH_TOKEN'], 'tok-1');
      expect(env['CODEBUDDY_INTERNET_ENVIRONMENT'], 'internal');
      expect(env.containsKey('HOME'), isFalse);
      expect(env.containsKey('USERPROFILE'), isFalse);
      expect(env['CODEBUDDY_CONFIG_DIR'], endsWith('/.codebuddy'));
      expect(env['WORKBUDDY_CONFIG_DIR'], env['CODEBUDDY_CONFIG_DIR']);
      expect(env['CODEBUDDY_HOME'], env['CODEBUDDY_CONFIG_DIR']);
      expect(env['HTTP_PROXY'], 'http://127.0.0.1:7890');
      expect(env['HTTPS_PROXY'], 'http://127.0.0.1:7890');
      expect(env['ALL_PROXY'], 'http://127.0.0.1:7890');

      final alice = store.accounts.first;
      store.updateProxy(alice.id, 'http://127.0.0.1:8888');
      store.updateMeta(alice.id, note: '主力号', tags: ['VIP', '工作']);
      expect(store.effectiveProxyFor(store.activeAccount), 'http://127.0.0.1:8888');
      expect(store.accounts.first.note, '主力号');
      expect(store.allTags, ['VIP', '工作']);
    },
  );

  test('parseSummaryResponse resolves official Chinese TCACA package names', () {
    final snapshot = parseSummaryResponse({
      'code': 0,
      'data': {
        'Packages': [
          {
            'PackageCode': 'TCACA_code_007_nzdH5h4Nl0',
            'CycleCapacitySizePrecise': 4574,
            'CycleCapacityRemainPrecise': 3282.8,
            'CycleCapacityUsedPrecise': 1291.2,
          },
          {
            'PackageCode': 'TCACA_code_008_cfWoLwvjU4',
            'CycleCapacitySizePrecise': 500,
            'CycleCapacityRemainPrecise': 500,
            'CycleCapacityUsedPrecise': 0,
          },
          {
            'PackageCode': 'TCACA_code_009_0XmEQc2xOf',
            'CycleCapacitySizePrecise': 0,
            'CycleCapacityRemainPrecise': 0,
            'CycleCapacityUsedPrecise': 0,
          },
        ],
      },
    });

    expect(snapshot.total, 5074);
    expect(snapshot.remaining, closeTo(3782.8, 0.01));
    expect(snapshot.packages.map((p) => p.displayName), [
      '平台奖励积分',
      '版本基础用量',
    ]);
  });

  testWidgets('CodeBuddySettingsPage renders Antigravity-style layout and Chinese quotas', (
    tester,
  ) async {
    final store = CodeBuddyAccountsStore(persist: false);
    store.setModels(const [
      CodeBuddyModelEntry(
        id: 'glm-5.3-flash',
        name: 'GLM-5.3-Flash',
        description: 'x0.11 credits',
        enabled: true,
      ),
    ]);
    final saved = <String, Object?>{};
    final providers = ModelProviders(
      read: (key) => saved[key],
      write: (key, value) async => saved[key] = value,
    );
    await providers.save(
      const ModelProvider(
        id: 'codebuddy',
        name: 'CodeBuddy',
        protocol: ProviderProtocol.codebuddy,
        enabled: true,
        models: [
          ProviderModel(
            id: 'glm-5.3-flash',
            label: 'GLM-5.3-Flash',
            contextWindow: 1000000,
            efforts: ['low', 'high'],
            enabled: true,
          ),
        ],
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: CodeBuddySettingsPage(providers: providers, store: store),
        ),
      ),
    );

    expect(find.text('CodeBuddy 账号管理'), findsOneWidget);
    expect(find.text('启用 CodeBuddy (ACP)'), findsOneWidget);
    expect(find.text('添加模型'), findsOneWidget);
    expect(find.text('模型配置'), findsOneWidget);

    await tester.tap(find.text('模型配置'));
    await tester.pumpAndSettle();
    expect(find.text('CodeBuddy 模型配置'), findsOneWidget);
    expect(find.text('GLM-5.3-Flash'), findsOneWidget);
    expect(find.textContaining('1M'), findsOneWidget);
    expect(find.text('0.11x'), findsOneWidget);
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('JSON 导入'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byType(TextField).last,
      '[{"uid":"u-9","nickname":"TestUser","access_token":"tok-9","variant":"cn"}]',
    );
    await tester.tap(find.text('导入'));
    await tester.pumpAndSettle();

    store.updateQuota(
      store.accounts.first.id,
      const CodeBuddyQuotaSnapshot(
        total: 5074,
        remaining: 3782.8,
        used: 1291.2,
        packages: [
          CodeBuddyCreditPackage(
            code: 'TCACA_code_007_nzdH5h4Nl0',
            name: 'TCACA_code_007_nzdH5h4Nl0',
            total: 4574,
            remaining: 3282.8,
            used: 1291.2,
          ),
        ],
      ),
    );
    await tester.pump();

    expect(find.text('TestUser'), findsOneWidget);
    expect(find.text('当前总积分'), findsOneWidget);
    expect(find.text('3782.8 / 5074'), findsOneWidget);
    expect(find.text('75%'), findsOneWidget);
    expect(find.text('平台奖励积分'), findsOneWidget);
    expect(find.text('账号备注'), findsOneWidget);
    expect(find.text('代理'), findsOneWidget);
  });

  testWidgets(
    'CodeBuddy account cards keep identical width and height regardless of package count',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final store = CodeBuddyAccountsStore(persist: false);
      store.upsertAccount(
        const CodeBuddyAccount(
          id: 'cb-1',
          nickname: 'tulh1320',
          accessToken: 'tok-1',
          variant: CodeBuddyVariant.cn,
          quota: CodeBuddyQuotaSnapshot(
            total: 2700,
            remaining: 2700,
            used: 0,
            packages: [
              CodeBuddyCreditPackage(
                code: 'TCACA_code_007_nzdH5h4Nl0',
                name: '平台奖励积分',
                total: 700,
                remaining: 700,
                used: 0,
              ),
              CodeBuddyCreditPackage(
                code: 'TCACA_code_008_cfWoLwvjU4',
                name: '版本基础用量',
                total: 500,
                remaining: 500,
                used: 0,
              ),
              CodeBuddyCreditPackage(
                code: 'TCACA_code_029_6wCGEWquYy',
                name: '平台奖励积分',
                total: 1500,
                remaining: 1500,
                used: 0,
              ),
            ],
          ),
        ),
      );
      store.upsertAccount(
        const CodeBuddyAccount(
          id: 'cb-2',
          nickname: 'qxnn3453',
          accessToken: 'tok-2',
          variant: CodeBuddyVariant.cn,
          quota: CodeBuddyQuotaSnapshot(
            total: 5181,
            remaining: 3252,
            used: 1929,
            packages: [
              CodeBuddyCreditPackage(
                code: 'TCACA_code_007_nzdH5h4Nl0',
                name: '平台奖励积分',
                total: 4681,
                remaining: 2873.5,
                used: 1807.5,
              ),
              CodeBuddyCreditPackage(
                code: 'TCACA_code_008_cfWoLwvjU4',
                name: '版本基础用量',
                total: 500,
                remaining: 378.5,
                used: 121.5,
              ),
            ],
          ),
        ),
        activate: true,
      );
      store.upsertAccount(
        const CodeBuddyAccount(
          id: 'cb-3',
          nickname: 'ai-empty',
          accessToken: 'tok-3',
          variant: CodeBuddyVariant.ai,
          note: '国际版备用账号备注',
          tags: ['备用'],
        ),
      );

      final saved = <String, Object?>{};
      final providers = ModelProviders(
        read: (key) => saved[key],
        write: (key, value) async => saved[key] = value,
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: CodeBuddySettingsPage(providers: providers, store: store),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Total credits shown for both accounts with quota.
      expect(find.text('当前总积分'), findsNWidgets(3));
      expect(find.text('2700 / 2700'), findsOneWidget);
      expect(find.text('3252 / 5181'), findsOneWidget);
      expect(find.text('63%'), findsOneWidget);

      // All 3 cards in the same row must have identical width and height,
      // and higher remaining credits (qxnn3453: 3252) sorts before tulh1320 (2700).
      final frames = find.byType(AccountCardFrame);
      expect(frames, findsNWidgets(3));
      final sizes = [
        for (var i = 0; i < 3; i++) tester.getSize(frames.at(i)),
      ];
      expect(sizes[0].height, closeTo(sizes[1].height, 0.5));
      expect(sizes[1].height, closeTo(sizes[2].height, 0.5));
      expect(sizes[0].width, closeTo(sizes[1].width, 0.5));
      expect(sizes[1].width, closeTo(sizes[2].width, 0.5));
      expect(
        tester.getTopLeft(find.text('qxnn3453')).dx,
        lessThan(tester.getTopLeft(find.text('tulh1320')).dx),
      );
    },
  );

  test('parseCheckinResponse handles success, already checked in, and error', () {
    const account = CodeBuddyAccount(
      id: 'cb-1',
      accessToken: 'tok-1',
      variant: CodeBuddyVariant.cn,
    );

    final ok = parseCheckinResponse(account, {'code': 0});
    expect(ok.outcome, CodeBuddyCheckinOutcome.checkedIn);
    expect(ok.account.checkedInToday, isTrue);

    final already = parseCheckinResponse(account, {
      'code': 1001,
      'message': '今日已签到，请勿重复签到',
    });
    expect(already.outcome, CodeBuddyCheckinOutcome.already);
    expect(already.account.checkedInToday, isTrue);

    final err = parseCheckinResponse(account, {
      'code': 500,
      'message': '服务器繁忙',
    });
    expect(err.outcome, CodeBuddyCheckinOutcome.error);
    expect(err.account.checkedInToday, isFalse);
  });

  test('CodeBuddyAutoCheckinService triggers only after scheduled time', () async {
    final store = CodeBuddyAccountsStore(persist: false);
    store.upsertAccount(
      const CodeBuddyAccount(
        id: 'cn-1',
        accessToken: 'tok-cn',
        variant: CodeBuddyVariant.cn,
      ),
    );
    store.upsertAccount(
      const CodeBuddyAccount(
        id: 'ai-1',
        accessToken: 'tok-ai',
        variant: CodeBuddyVariant.ai,
      ),
    );
    store.setAutoCheckin(enabled: true, hour: 9, minute: 30);

    var currentNow = DateTime(2026, 12, 2, 9, 29);
    final checkedIds = <String>[];
    final service = CodeBuddyAutoCheckinService(
      now: () => currentNow,
      checkinRunner: (acc, {proxy}) async {
        checkedIds.add(acc.id);
        return CodeBuddyCheckinResult(
          account: acc.copyWith(
            lastCheckinDate: CodeBuddyAccount.todayDateKey(currentNow),
            lastCheckinMessage: '签到成功',
          ),
          outcome: CodeBuddyCheckinOutcome.checkedIn,
          message: '签到成功',
        );
      },
      quotaRunner: (acc, {proxy}) async => (
        account: acc,
        quota: CodeBuddyQuotaSnapshot(
          total: 100,
          remaining: 100,
          used: 0,
          updatedAt: currentNow,
        ),
      ),
    );

    expect(await service.checkAndRunIfDue(store), 0);
    expect(checkedIds, isEmpty);

    currentNow = DateTime(2026, 12, 2, 9, 30);
    expect(await service.checkAndRunIfDue(store), 1);
    expect(checkedIds, ['cn-1']);
    expect(store.accounts.first.quota?.remaining, 100);

    // Same day does not re-trigger.
    expect(await service.checkAndRunIfDue(store), 0);
    expect(checkedIds, ['cn-1']);
  });

  test('autoRotateOnQuotaExhausted rotates to best available account when enabled', () {
    final store = CodeBuddyAccountsStore(persist: false);
    store.upsertAccount(
      const CodeBuddyAccount(
        id: 'cn-1',
        accessToken: 'tok-1',
        variant: CodeBuddyVariant.cn,
        quota: CodeBuddyQuotaSnapshot(total: 100, remaining: 50, used: 50),
      ),
      activate: true,
    );
    store.upsertAccount(
      const CodeBuddyAccount(
        id: 'cn-2',
        accessToken: 'tok-2',
        variant: CodeBuddyVariant.cn,
        quota: CodeBuddyQuotaSnapshot(total: 100, remaining: 30, used: 70),
      ),
    );
    store.upsertAccount(
      const CodeBuddyAccount(
        id: 'cn-3',
        accessToken: 'tok-3',
        variant: CodeBuddyVariant.cn,
        quota: CodeBuddyQuotaSnapshot(total: 100, remaining: 80, used: 20),
      ),
    );
    store.upsertAccount(
      const CodeBuddyAccount(
        id: 'ai-1',
        accessToken: 'tok-ai',
        variant: CodeBuddyVariant.ai,
        quota: CodeBuddyQuotaSnapshot(total: 100, remaining: 99, used: 1),
      ),
    );

    // Disabled by default: exhausting cn-1 does not rotate.
    expect(store.autoRotateOnQuotaExhausted, isFalse);
    store.updateQuota(
      'cn-1',
      const CodeBuddyQuotaSnapshot(total: 100, remaining: 0, used: 100),
    );
    expect(store.activeId, 'cn-1');

    // Enabled: exhausting active account prefers same-variant highest remaining (cn-3).
    store.setAutoRotateOnQuotaExhausted(true);
    store.updateQuota(
      'cn-1',
      const CodeBuddyQuotaSnapshot(total: 100, remaining: 0, used: 100),
    );
    expect(store.activeId, 'cn-3');

    // Exhausting cn-3 rotates to remaining cn-2.
    store.updateQuota(
      'cn-3',
      const CodeBuddyQuotaSnapshot(total: 100, remaining: 0, used: 100),
    );
    expect(store.activeId, 'cn-2');

    // Exhausting cn-2 falls back to another variant with remaining quota (ai-1).
    store.updateQuota(
      'cn-2',
      const CodeBuddyQuotaSnapshot(total: 100, remaining: 0, used: 100),
    );
    expect(store.activeId, 'ai-1');

    // Exhausting ai-1 when all others are exhausted stays on ai-1.
    store.updateQuota(
      'ai-1',
      const CodeBuddyQuotaSnapshot(total: 100, remaining: 0, used: 100),
    );
    expect(store.activeId, 'ai-1');
  });

  test(
    'CodeBuddyAccountsStore supports random and roundRobin per-request rotation with cooldowns',
    () {
      final store = CodeBuddyAccountsStore(persist: false);
      store.upsertAccount(
        const CodeBuddyAccount(
          id: 'cn-1',
          accessToken: 'tok-1',
          variant: CodeBuddyVariant.cn,
          quota: CodeBuddyQuotaSnapshot(total: 100, remaining: 50, used: 50),
        ),
        activate: true,
      );
      store.upsertAccount(
        const CodeBuddyAccount(
          id: 'cn-2',
          accessToken: 'tok-2',
          variant: CodeBuddyVariant.cn,
          quota: CodeBuddyQuotaSnapshot(total: 100, remaining: 80, used: 20),
        ),
      );
      store.upsertAccount(
        const CodeBuddyAccount(
          id: 'cn-3',
          accessToken: 'tok-3',
          variant: CodeBuddyVariant.cn,
          quota: CodeBuddyQuotaSnapshot(total: 100, remaining: 0, used: 100),
        ),
      );
      store.upsertAccount(
        const CodeBuddyAccount(
          id: 'cn-4',
          accessToken: 'tok-4',
          variant: CodeBuddyVariant.cn,
          quota: CodeBuddyQuotaSnapshot(total: 100, remaining: 60, used: 40),
        ),
      );

      // Random mode skips exhausted cn-3 and avoids repeating current account.
      store.setRotationMode(CodeBuddyRotationMode.random);
      final rng = math.Random(42);
      var prev = store.activeId;
      final seen = <String>{};
      for (var i = 0; i < 8; i++) {
        final picked = store.pickAccountForRequest(
          currentAccountId: prev,
          random: rng,
        );
        expect(picked, isNotNull);
        expect(picked!.id, isNot('cn-3'));
        expect(picked.id, isNot(prev));
        seen.add(picked.id);
        prev = picked.id;
      }
      expect(seen, containsAll(['cn-1', 'cn-2', 'cn-4']));

      // Cooldown temporarily excludes cn-2 without zeroing its cached credits.
      final t0 = DateTime(2026, 12, 4, 1, 0, 0);
      store.markRateLimited('cn-2', duration: const Duration(minutes: 2), now: t0);
      expect(store.isCoolingDown('cn-2', now: t0), isTrue);
      expect(
        store.accounts.firstWhere((a) => a.id == 'cn-2').quota!.remaining,
        80,
      );
      for (var i = 0; i < 5; i++) {
        final picked = store.pickAccountForRequest(
          currentAccountId: prev,
          random: rng,
          now: t0.add(const Duration(seconds: 30)),
        );
        expect(picked!.id, isNot('cn-2'));
        expect(picked.id, isNot('cn-3'));
        prev = picked.id;
      }
      // After cooldown expires, cn-2 is eligible again.
      expect(
        store.isCoolingDown('cn-2', now: t0.add(const Duration(minutes: 3))),
        isFalse,
      );

      // Round-robin advances in list order (cn-1 -> cn-2 -> cn-4 -> cn-1), skipping cn-3.
      store.setRotationMode(CodeBuddyRotationMode.roundRobin);
      store.setActive('cn-1');
      final rr = <String>[];
      var cur = 'cn-1';
      for (var i = 0; i < 4; i++) {
        final next = store.pickAccountForRequest(
          currentAccountId: cur,
          now: t0.add(const Duration(minutes: 3)),
        );
        rr.add(next!.id);
        cur = next.id;
      }
      expect(rr, ['cn-2', 'cn-4', 'cn-1', 'cn-2']);
    },
  );
}
