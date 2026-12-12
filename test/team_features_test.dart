import 'dart:io';

import 'package:devvault/app/layout.dart';
import 'package:devvault/app/routes.dart';
import 'package:devvault/app/team_features.dart';
import 'package:devvault/data/providers.dart';
import 'package:devvault/data/team_vaults.dart';
import 'package:devvault/data/vault_session.dart';
import 'package:devvault/features/vault/vault_switcher.dart';
import 'package:devvault/shared/desktop_ui.dart';
import 'package:flutter/gestures.dart' show kSecondaryButton;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vault_core/vault_core.dart';

import 'team_fixture.dart';
import 'test_overrides.dart';

class _Fake extends TeamFeatures {
  _Fake(this.done);

  final List<String> done;

  @override
  bool get isAvailable => true;

  @override
  List<DesktopMenuAction> vaultActions(BuildContext context, WidgetRef ref) => [
    DesktopMenuAction('Members…', () => done.add('members'), startsGroup: true),
  ];

  @override
  List<DesktopMenuAction> itemActions(
    BuildContext context,
    WidgetRef ref,
    Item item,
  ) => [DesktopMenuAction('Share…', () => done.add('share ${item.title}'))];

  @override
  List<Widget> problemActions(
    BuildContext context,
    WidgetRef ref,
    TeamVaultState vault,
  ) => [
    DesktopButton(
      label: 'Fix',
      onPressed: () => done.add('fix ${vault.problem!.kind.name}'),
    ),
  ];

  @override
  Widget? notice(BuildContext context, WidgetRef ref, TeamVaultState vault) =>
      DesktopStrip(text: 'About ${vault.name}', actions: const []);
}

/// P8-17: the team screens plug in, and the app is whole without them.
void main() {
  setUpAll(loadTestCrypto);
  late TeamFixture team;
  late List<String> done;
  setUp(() {
    team = TeamFixture();
    done = [];
  });

  Future<void> pump(WidgetTester tester, {bool plugged = true}) async {
    tester.view
      ..physicalSize = const Size(1440, 900)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pumpUnlockedApp(
      tester,
      location: Routes.vault(),
      vault: TestVault.sample,
      layout: AppLayout.desktop,
      overrides: [
        ...team.storage,
        if (plugged) teamFeaturesProvider.overrideWithValue(_Fake(done)),
      ],
    );
  }

  VaultSessionNotifier session(WidgetTester tester) =>
      appContainer(tester).read(vaultSessionProvider.notifier);

  testWidgets('without them: no menu, no commands, no team vaults', (
    tester,
  ) async {
    await pump(tester, plugged: false);
    expect(appContainer(tester).read(teamVaultsEnabledProvider), isFalse);
    expect(find.text('DevVault'), findsOneWidget);
    await tester.tap(
      find.text('Upload keystore').first,
      buttons: kSecondaryButton,
    );
    await tester.pumpAndSettle();
    expect(find.text('Edit item…'), findsOneWidget);
    expect(find.text('Share…'), findsNothing);
  });

  testWidgets('their commands are in the switcher and the item menu', (
    tester,
  ) async {
    await pump(tester);
    await tester.tap(find.byType(VaultSwitcher));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Members…'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.text('Upload keystore').first,
      buttons: kSecondaryButton,
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Share…'));
    await tester.pumpAndSettle();
    expect(done, ['members', 'share Upload keystore']);
  });

  testWidgets('their notice and fixes show for a team vault in front', (
    tester,
  ) async {
    await pump(tester);
    expect(find.textContaining('About'), findsNothing);
    final id = await team.create(tester);
    await team.show(tester, id);
    await tester.pumpAndSettle();
    expect(find.text('About Acme mobile'), findsOneWidget);
    expect(find.text('Fix'), findsNothing);

    // Somebody puts an old vault.json back.
    await tester.runAsync(() async {
      final old = (await team.bucket.get('$id/vault.json'))!.bytes;
      final teams = appContainer(tester).read(teamVaultsProvider.notifier);
      await teams.rotateKey(id);
      await team.bucket.put('$id/vault.json', old);
      await expectLater(
        teams.rotateKey(id),
        throwsA(isA<MemberListRejected>()),
      );
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('older member list'), findsOneWidget);
    await tester.tap(find.text('Fix'));
    expect(done, ['fix rolledBack']);
  });

  testWidgets('their rule makes a vault read-only, at once, and only team '
      'vaults', (tester) async {
    await pump(tester);
    final id = await team.create(tester);
    await team.show(tester, id);
    await tester.pumpAndSettle();
    expect(find.text('New'), findsOneWidget);

    final policy = appContainer(tester).read(editPolicyProvider)
      ..rule = (vault) => 'The trial has ended.';
    await tester.pumpAndSettle();
    expect(find.text('The trial has ended.'), findsOneWidget);
    expect(find.text('New'), findsNothing);
    final item = session(tester).newItem(ItemType.genericSecret, 'X');
    await expectLater(
      session(tester).saveItem(item),
      throwsA(isA<VaultReadOnly>()),
    );
    // Members can still be removed and the key replaced.
    await tester.runAsync(
      () =>
          appContainer(tester).read(teamVaultsProvider.notifier).rotateKey(id),
    );

    await team.show(
      tester,
      (appContainer(
        tester,
      ).read(vaultSessionProvider) as Unlocked).personal.vaultId,
    );
    await tester.pumpAndSettle();
    expect(find.text('New'), findsOneWidget);

    policy.rule = null;
    await team.show(tester, id);
    await tester.pumpAndSettle();
    expect(find.text('New'), findsOneWidget);
  });

  test('the public app does not name the private package', () {
    final named = [
      for (final dir in ['lib', 'packages', 'test', 'integration_test'])
        for (final f in Directory(dir).listSync(recursive: true))
          if (f is File &&
              f.path.endsWith('.dart') &&
              !f.path.contains('packages/devvault_team/') &&
              !f.path.endsWith('team_features_test.dart') &&
              f.readAsStringSync().contains('package:devvault_team'))
            f.path,
    ];
    expect(named, isEmpty);
    expect(
      File('pubspec.yaml').readAsStringSync(),
      isNot(contains('devvault_team')),
    );
    expect(
      File('pubspec.lock').readAsStringSync(),
      isNot(contains('devvault_team')),
    );
  });
}
