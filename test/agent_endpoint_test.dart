import 'dart:io';

import 'package:agent_bridge/agent_bridge.dart' show isPrivateDirectory;
import 'package:devvault/services/agent_socket.dart';
import 'package:flutter_test/flutter_test.dart';

/// Where AI agents reach the app on Linux (P5-11, ADR-0006).
void main() {
  late Directory runtime;

  setUp(() async {
    runtime = await Directory.systemTemp.createTemp('devvault_runtime_');
    addTearDown(() => runtime.delete(recursive: true));
  });

  test('Linux: serves at the shared socket path, making its folder '
      'private', () async {
    final socket = '${runtime.path}/state/devvault/devvault.sock';
    final endpoint = AgentEndpoint.linux(
      {},
      '/opt/devvault/devvault',
      socket: socket,
    );
    expect(endpoint?.socket, socket);
    expect(isPrivateDirectory('${runtime.path}/state/devvault'), isTrue);
    expect(endpoint?.helper, isNull, reason: 'no helper in this "bundle"');
  });

  test('Linux: a folder that is a link turns agents off', () async {
    final target = await Directory('${runtime.path}/target').create();
    final link = await Link('${runtime.path}/link').create(target.path);
    expect(
      AgentEndpoint.linux({}, '/x/devvault', socket: '${link.path}/s.sock'),
      isNull,
    );
  });

  test('the helper: the AppImage with --mcp, or the one in the '
      'bundle', () async {
    final socket = '${runtime.path}/devvault.sock';
    final appImage = AgentEndpoint.linux(
      {'APPIMAGE': '/home/a/devvault-linux-x64.AppImage'},
      '/tmp/.mount_x/usr/lib/devvault/devvault',
      socket: socket,
    );
    expect(appImage?.helper, '/home/a/devvault-linux-x64.AppImage');
    expect(appImage?.helperArgs, ['--mcp']);

    final bundle = await Directory.systemTemp.createTemp('devvault_bundle_');
    addTearDown(() => bundle.delete(recursive: true));
    await File('${bundle.path}/devvault-mcp').writeAsString('');
    final tarball = AgentEndpoint.linux(
      {},
      '${bundle.path}/devvault',
      socket: socket,
    );
    expect(tarball?.helper, '${bundle.path}/devvault-mcp');
    expect(tarball?.helperArgs, isEmpty);
  });

  test('macOS: only the sandboxed app serves agents', () {
    expect(AgentEndpoint.macOS({'HOME': '/Users/a'}, '/x'), isNull);
    final endpoint = AgentEndpoint.macOS({
      'HOME': '/Users/a/Library/Containers/com.binarycastle.devvault/Data',
    }, '/Applications/DevVault.app/Contents/MacOS/DevVault');
    expect(
      endpoint?.helper,
      '/Applications/DevVault.app/Contents/Helpers/devvault-mcp',
    );
  });
}
