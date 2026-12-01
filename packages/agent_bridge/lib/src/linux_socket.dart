import 'dart:io';

/// The socket's file name on Linux.
const String linuxSocketName = 'devvault.sock';

/// Where the app serves agents on Linux (PROTOCOL.md §1). The app and the
/// helper work it out the same way, from the user's id and the file
/// system rather than the environment, which differs between a desktop
/// launcher and the terminal an MCP client runs in:
///
/// 1. The user's runtime directory, `/run/user/<uid>` (what
///    `$XDG_RUNTIME_DIR` names in a desktop session), when it is a
///    directory only its owner can open.
/// 2. Otherwise [linuxFallbackSocketDir], which the app creates and keeps
///    at 0700 ([ensurePrivateDirectory]). For systems without a runtime
///    directory: no systemd-logind, WSL, a container.
///
/// Null when neither can be worked out (no uid, no `$HOME`).
String? linuxSocketPath({
  required String? home,
  String procStatus = '/proc/self/status',
  String runUser = '/run/user',
}) {
  final uid = _uid(procStatus);
  if (uid != null) {
    final runtime = '$runUser/$uid';
    if (isPrivateDirectory(runtime)) return '$runtime/$linuxSocketName';
  }
  if (home == null || home.isEmpty) return null;
  return '${linuxFallbackSocketDir(home)}/$linuxSocketName';
}

/// The socket's folder when there is no runtime directory.
String linuxFallbackSocketDir(String home) => '$home/.local/state/devvault';

/// Whether [path] is a directory, not a link, that no one but its owner
/// may open (no group or other bits).
bool isPrivateDirectory(String path) {
  if (FileSystemEntity.typeSync(path, followLinks: false) !=
      FileSystemEntityType.directory) {
    return false;
  }
  return FileStat.statSync(path).mode & 0x3F == 0; // 0o077
}

/// Creates [path] if needed and sets it to 0700. Returns whether it is a
/// private directory afterwards; false when it is a link or can't be made
/// private.
bool ensurePrivateDirectory(String path) {
  try {
    if (FileSystemEntity.typeSync(path, followLinks: false) ==
        FileSystemEntityType.notFound) {
      Directory(path).createSync(recursive: true);
    }
    if (FileSystemEntity.typeSync(path, followLinks: false) !=
        FileSystemEntityType.directory) {
      return false;
    }
    if (!isPrivateDirectory(path)) {
      Process.runSync('chmod', ['700', path]);
    }
    return isPrivateDirectory(path);
  } on Object {
    return false;
  }
}

/// The real user id, from the `Uid:` line of [procStatus].
int? _uid(String procStatus) {
  try {
    for (final line in File(procStatus).readAsLinesSync()) {
      if (line.startsWith('Uid:')) {
        return int.tryParse(line.substring(4).trim().split(RegExp(r'\s+'))[0]);
      }
    }
  } on Object {
    // Not Linux, or no /proc.
  }
  return null;
}
