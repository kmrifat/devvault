@TestOn('mac-os || linux')
library;

import 'dart:io';

import 'package:agent_bridge/agent_bridge.dart';
import 'package:test/test.dart';

/// Where the app serves agents on Linux, as the app and the helper both
/// work it out (PROTOCOL.md §1).
void main() {
  late Directory root;
  late String procStatus;
  late String runUser;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('devvault_linux_socket_');
    addTearDown(() => root.delete(recursive: true));
    procStatus = '${root.path}/status';
    await File(procStatus)
        .writeAsString('Name:\tdevvault\nUid:\t1000\t1000\t1000\t1000\n');
    runUser = '${root.path}/run/user';
  });

  Future<void> chmod(String mode, String path) async =>
      expect((await Process.run('chmod', [mode, path])).exitCode, 0);

  String? path({String? home = '/home/a'}) =>
      linuxSocketPath(home: home, procStatus: procStatus, runUser: runUser);

  test('the runtime directory, /run/user/<uid>, when it is private', () async {
    await Directory('$runUser/1000').create(recursive: true);
    await chmod('700', '$runUser/1000');
    expect(path(), '$runUser/1000/devvault.sock');
    // Whatever the environment says: the helper finds the same place.
    expect(path(home: null), '$runUser/1000/devvault.sock');
  });

  test('a folder in the home without a runtime directory', () {
    expect(path(), '/home/a/.local/state/devvault/devvault.sock');
  });

  test('a runtime directory others can open, or a link, is not used', () async {
    await Directory('$runUser/1000').create(recursive: true);
    await chmod('755', '$runUser/1000');
    expect(path(), '/home/a/.local/state/devvault/devvault.sock');

    await Directory('$runUser/1000').delete();
    final elsewhere = await Directory('${root.path}/elsewhere').create();
    await chmod('700', elsewhere.path);
    await Link('$runUser/1000').create(elsewhere.path);
    expect(path(), '/home/a/.local/state/devvault/devvault.sock');
  });

  test('none without a uid or a home', () async {
    await File(procStatus).writeAsString('Name:\tdevvault\n');
    expect(path(home: null), isNull);
    expect(path(home: ''), isNull);
  });

  group('ensurePrivateDirectory', () {
    test('makes the folder and its parents, at 0700', () {
      final dir = '${root.path}/home/.local/state/devvault';
      expect(ensurePrivateDirectory(dir), isTrue);
      expect(isPrivateDirectory(dir), isTrue);
    });

    test('closes a folder others can open', () async {
      final dir = await Directory('${root.path}/open').create();
      await chmod('755', dir.path);
      expect(isPrivateDirectory(dir.path), isFalse);
      expect(ensurePrivateDirectory(dir.path), isTrue);
      expect(isPrivateDirectory(dir.path), isTrue);
    });

    test('refuses a link or a file', () async {
      final target = await Directory('${root.path}/target').create();
      await chmod('700', target.path);
      final link = await Link('${root.path}/link').create(target.path);
      expect(ensurePrivateDirectory(link.path), isFalse);
      final file = await File('${root.path}/file').create();
      expect(ensurePrivateDirectory(file.path), isFalse);
    });
  });
}
