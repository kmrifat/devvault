@Tags(['golden'])
library;

import 'package:devvault/app/routes.dart';
import 'package:devvault/features/vault/vault_switcher.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../team_fixture.dart';
import '../test_overrides.dart';
import 'harness.dart';

/// Frame T01: several vaults (P8-10). Drawn in code first
/// (docs/design/desktop.md).
void main() {
  setUpAll(loadTestCrypto);

  Future<void> open(WidgetTester tester, TeamFixture team) async {
    final id = await team.create(tester, sample: true);
    await team.add(tester, id, 'Ben');
    await team.show(tester, id);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byType(VaultSwitcher));
  }

  for (final (suffix, brightness) in [
    ('', Brightness.dark),
    ('-light', Brightness.light),
  ]) {
    final team = TeamFixture();
    shot(
      'T01-vault-switcher$suffix',
      Routes.vault(),
      sample: true,
      brightness: brightness,
      overrides: team.overrides,
      interact: (tester) => open(tester, team),
    );
  }
  for (final kit in otherKits) {
    final team = TeamFixture();
    shot(
      'T01-vault-switcher-${kit.name}-light',
      Routes.vault(),
      sample: true,
      brightness: Brightness.light,
      kit: kit,
      overrides: team.overrides,
      interact: (tester) => open(tester, team),
    );
  }

  final viewer = TeamFixture();
  shot(
    'T01b-vault-viewer-light',
    Routes.vault(),
    brightness: Brightness.light,
    overrides: viewer.overrides,
    interact: (tester) async {
      final id = await viewer.joined(tester, sample: true);
      await viewer.show(tester, id);
    },
  );
}
