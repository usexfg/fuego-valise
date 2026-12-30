import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// A daemon that is started again, with growing pauses, whenever it ends
/// without [stop] having been called.
class SupervisedProcess {
  SupervisedProcess(
    this.name, {
    this.readyLine,
    this.firstPause = const Duration(seconds: 1),
    this.longestPause = const Duration(seconds: 30),
  });

  static const _linesKept = 40;
  static const _lineShownAtMost = 300;
  static const _steadyAfter = Duration(minutes: 1);
  static const _outputWait = Duration(seconds: 1);

  final String name;

  /// The line the daemon prints once it holds its port. Null: it prints none.
  final String? readyLine;
  final Duration firstPause;
  final Duration longestPause;

  ({String binary, List<String> arguments, Map<String, String>? environment})?
  _command;
  Process? _process;
  Timer? _restart;
  int _quickFailures = 0;
  bool _saidReady = false;
  final ListQueue<String> _output = ListQueue();

  /// Why the process is not running although it should be.
  String? failure;

  /// Called after every start, once it holds its port, and every unexpected end.
  VoidCallback? onChange;

  bool get isWanted => _command != null;
  bool get isRunning => _process != null;

  /// Until then another program may be the one answering on its port.
  bool get holdsItsPort => isRunning && (readyLine == null || _saidReady);
  int? get pid => _process?.pid;

  Future<void> start(
    String binary,
    List<String> arguments, {
    Map<String, String>? environment,
  }) async {
    if (isWanted) throw StateError('$name is already started');
    _command = (binary: binary, arguments: arguments, environment: environment);
    _quickFailures = 0;
    failure = null;
    await _spawn();
  }

  Future<void> _spawn() async {
    final command = _command;
    if (command == null) return;
    _output.clear();
    final startedAt = DateTime.now();
    final Process process;
    try {
      process = await Process.start(
        command.binary,
        command.arguments,
        environment: command.environment,
      );
    } on ProcessException catch (error) {
      _failed('could not start: ${error.message}');
      return;
    }
    if (!identical(command, _command)) {
      process.kill();
      return;
    }
    _process = process;
    _saidReady = false;
    failure = null;
    final output = Future.wait([
      _collect(process, process.stdout),
      _collect(process, process.stderr),
    ]);
    unawaited(
      process.exitCode.then((code) async {
        await output.timeout(_outputWait, onTimeout: () => const []);
        if (!identical(process, _process)) return;
        _process = null;
        if (DateTime.now().difference(startedAt) > _steadyAfter) {
          _quickFailures = 0;
        }
        _failed(_endReason(code));
      }),
    );
    onChange?.call();
  }

  Future<void> _collect(Process process, Stream<List<int>> stream) => stream
      .transform(const Utf8Decoder(allowMalformed: true))
      .transform(const LineSplitter())
      .forEach((line) {
        if (line.trim().isEmpty) return;
        if (line == readyLine && identical(process, _process)) {
          _saidReady = true;
          onChange?.call();
        }
        if (_output.length == _linesKept) _output.removeFirst();
        _output.add(line);
        if (kDebugMode) debugPrint('[$name] $line');
      })
      .catchError((_) {});

  String _endReason(int code) {
    final said =
        _output
            .where((line) => line.toLowerCase().contains('error'))
            .lastOrNull ??
        _output.lastOrNull;
    if (said == null) return 'stopped with code $code';
    final shown = said.length > _lineShownAtMost
        ? '${said.substring(0, _lineShownAtMost)}...'
        : said;
    return 'stopped with code $code: ${shown.trim()}';
  }

  void _failed(String reason) {
    failure = reason;
    debugPrint('[$name] $reason');
    if (isWanted) {
      final pause = firstPause * (1 << _quickFailures.clamp(0, 10));
      _quickFailures++;
      _restart = Timer(pause < longestPause ? pause : longestPause, _spawn);
    }
    onChange?.call();
  }

  /// Ends the process and waits for it, killing it only after [grace].
  /// [beforeSignal] can ask it to end in its own way first.
  Future<void> stop({
    required Duration grace,
    Future<void> Function(Process)? beforeSignal,
  }) async {
    _command = null;
    _restart?.cancel();
    _restart = null;
    failure = null;
    final process = _process;
    _process = null;
    if (process == null) return;
    if (beforeSignal != null) {
      await beforeSignal(process).catchError((_) {});
    } else {
      process.kill();
    }
    await process.exitCode.timeout(
      grace,
      onTimeout: () {
        process.kill(ProcessSignal.sigkill);
        return process.exitCode;
      },
    );
  }
}
