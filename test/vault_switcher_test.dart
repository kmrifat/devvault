import 'package:devvault/app/layout.dart';
import 'package:devvault/app/routes.dart';
import 'package:devvault/data/vault_session.dart';
import 'package:devvault/features/vault/vault_switcher.dart';
import 'package:devvault/shared/desktop_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vault_core/vault_core.dart';

import 'team_fixture.dart';
import 'test_overrides.dart';

/// P8-10: changing vaults, and a vault that can't be edited.
void main() {
  setUpAll(loadTestCrypto);
  late TeamFixture team;
  setUp(() => team = TeamFixture());

  Future<void> pump(WidgetTester tester) async {
    tester.view
      ..physicalSize = const Size(1440, 900)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await pumpUnlockedApp(
      tester,
      location: Routes.vault(),
      vault: TestVault.sample,
      layout: AppLayout.desktop,
      overrides: team.overrides,
    );
  }

  Unlocked session(WidgetTester tester) =>
      appContainer(tester).read(vaultSessionProvider) as Unlocked;

  testWidgets('with one vault the header is as it was, and no menu', (
    tester,
  ) async {
    await pump(tester);
    expect(find.text('DevVault'), findsOneWidget);
    expect(find.textContaining('this device'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(VaultSwitcher),
        matching: find.byType(DesktopContextMenu),
      ),
      findsNothing,
    );
  });

  testWidgets('the menu changes the vault, and the list starts over', (
    tester,
  ) async {
    await pump(tester);
    final id = await team.create(tester);
    await tester.pumpAndSettle();
    expect(find.text('Personal vault'), findsOneWidget);

    await tester.tap(find.byType(VaultSwitcher));
    await tester.pumpAndSettle();
    expect(find.text('Personal vault ✓'), findsOneWidget);
    await tester.tap(find.text('Acme mobile'));
    await tester.pumpAndSettle();
    expect(session(tester).front.id, id);
    expect(find.text('0 items · 1 member'), findsOneWidget);
    expect(find.text('Upload keystore'), findsNothing);
    expect(find.textContaining('R2'), findsOneWidget);

    // A new item goes into the vault in front.
    await tester.runAsync(
      () => appContainer(tester)
          .read(vaultSessionProvider.notifier)
          .saveItem(
            appContainer(tester)
                .read(vaultSessionProvider.notifier)
                .newItem(ItemType.genericSecret, 'Ours'),
          ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Ours'), findsWidgets);
    await team.show(tester, session(tester).personal.vaultId);
    await tester.pumpAndSettle();
    expect(find.text('Ours'), findsNothing);
  });

  testWidgets('a viewer is told, and offered nothing that edits', (
    tester,
  ) async {
    await pump(tester);
    final id = await team.joined(tester, sample: true);
    await team.show(tester, id);
    await tester.pumpAndSettle();
    expect(find.textContaining('You’re a viewer'), findsOneWidget);
    expect(find.text('New app'), findsNothing);
    expect(find.text('Import'), findsNothing);
    expect(find.text('New'), findsNothing);
    expect(find.text('New item…'), findsNothing);
    final item = session(tester).index.all.first;
    await tester.tap(find.text(item.title).first);
    await tester.pumpAndSettle();
    expect(find.text('Edit'), findsNothing);
    expect(find.bySemanticsLabel('Delete item…'), findsNothing);
    // The shortcut explains instead of opening a form.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
    expect(find.text('This vault is read-only'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
  });
}
