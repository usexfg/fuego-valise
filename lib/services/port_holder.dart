import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

const _fuegoPrograms = {
  'fuegod',
  'fuego_walletd',
  'libfuego_walletd.so',
  'xfg-swapd',
  'unified',
  'unifyd',
};

/// Ends a Fuego daemon that a previous run left listening on [port]. Returns why
/// the port is still taken, or null when it is free. Other programs are never
/// touched. A walletd needs up to [grace] to stop its own fuegod.
Future<String?> freePortOfOldDaemon(
  int port, {
  Duration grace = const Duration(seconds: 70),
}) async {
  if (await _isFree(port)) return null;
  final pid = await _listenerOn(port);
  if (pid == null || !await _isFuegoDaemon(pid)) {
    return 'port $port is in use by another program';
  }
  debugPrint('[daemon] ending pid $pid, left on port $port by an earlier run');
  Process.killPid(pid);
  final giveUp = DateTime.now().add(grace);
  while (await _isFuegoDaemon(pid)) {
    if (DateTime.now().isAfter(giveUp)) {
      Process.killPid(pid, ProcessSignal.sigkill);
      break;
    }
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  for (var attempt = 0; attempt < 20; attempt++) {
    if (await _isFree(port)) return null;
    await Future<void>.delayed(const Duration(milliseconds: 250));
  }
  return 'port $port did not become free';
}

Future<bool> _isFree(int port) async {
  try {
    final probe = await Socket.connect(
      InternetAddress.loopbackIPv4,
      port,
      timeout: const Duration(seconds: 1),
    );
    probe.destroy();
    return false;
  } on SocketException {
    return true;
  }
}

Future<int?> _listenerOn(int port) async {
  if (Platform.isLinux || Platform.isAndroid) return _listenerFromProc(port);
  if (Platform.isWindows) {
    final lines = await _outputOf('netstat', ['-ano', '-p', 'TCP']);
    for (final line in lines.split('\n')) {
      final columns = line.trim().split(RegExp(r'\s+'));
      if (columns.length >= 5 &&
          columns[1].endsWith(':$port') &&
          columns[3] == 'LISTENING') {
        return int.tryParse(columns[4]);
      }
    }
    return null;
  }
  final pids = await _outputOf('lsof', ['-ti', ':$port', '-sTCP:LISTEN']);
  return int.tryParse(pids.split('\n').first.trim());
}

/// Sandboxed Linux packages have no lsof.
Future<int?> _listenerFromProc(int port) async {
  const listening = '0A';
  final inodes = <String>{};
  for (final table in ['/proc/net/tcp', '/proc/net/tcp6']) {
    try {
      for (final line in (await File(table).readAsLines()).skip(1)) {
        final columns = line.trim().split(RegExp(r'\s+'));
        if (columns.length > 9 &&
            columns[3] == listening &&
            int.tryParse(columns[1].split(':').last, radix: 16) == port) {
          inodes.add('socket:[${columns[9]}]');
        }
      }
    } on FileSystemException {
      continue;
    }
  }
  if (inodes.isEmpty) return null;
  await for (final process in Directory('/proc').list(followLinks: false)) {
    final pid = int.tryParse(p.basename(process.path));
    if (pid == null) continue;
    try {
      await for (final handle in Directory(
        '${process.path}/fd',
      ).list(followLinks: false)) {
        if (inodes.contains(await Link(handle.path).target())) return pid;
      }
    } on FileSystemException {
      continue;
    }
  }
  return null;
}

Future<bool> _isFuegoDaemon(int pid) async {
  if (Platform.isWindows) {
    final row = await _outputOf('tasklist', [
      '/FI',
      'PID eq $pid',
      '/FO',
      'CSV',
      '/NH',
    ]);
    final image = RegExp('^"([^"]+)"').firstMatch(row.trim())?.group(1);
    return image != null &&
        _fuegoPrograms.contains(p.basenameWithoutExtension(image));
  }
  if (Platform.isLinux || Platform.isAndroid) {
    try {
      final command = await File('/proc/$pid/cmdline').readAsString();
      return _fuegoPrograms.contains(p.basename(command.split('\x00').first));
    } on FileSystemException {
      return false;
    }
  }
  final command = await _outputOf('ps', ['-o', 'comm=', '-p', '$pid']);
  return _fuegoPrograms.contains(p.basename(command.trim()));
}

Future<String> _outputOf(String program, List<String> arguments) async {
  try {
    return (await Process.run(program, arguments)).stdout as String;
  } on ProcessException {
    return '';
  }
}
