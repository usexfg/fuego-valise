@TestOn('linux || mac-os')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/services/supervised_process.dart';

void main() {
  late SupervisedProcess daemon;

  Future<void> until(bool Function() check) async {
    final giveUp = DateTime.now().add(const Duration(seconds: 5));
    while (!check()) {
      if (DateTime.now().isAfter(giveUp)) fail('did not happen in time');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  Future<void> run(String script) => daemon.start('/bin/sh', ['-c', script]);

  bool isAlive(int pid) =>
      Process.runSync('kill', ['-0', '$pid']).exitCode == 0;

  setUp(() {
    daemon = SupervisedProcess(
      'daemon',
      firstPause: const Duration(milliseconds: 50),
      longestPause: const Duration(milliseconds: 100),
    );
  });
  tearDown(() => daemon.stop(grace: const Duration(seconds: 1)));

  test('a killed daemon is started again', () async {
    await run('exec sleep 30');
    final first = daemon.pid!;
    Process.killPid(first, ProcessSignal.sigkill);
    await until(() => daemon.isRunning && daemon.pid != first);
    expect(daemon.isWanted, isTrue);
  });

  test(
    'it holds its port only once it says so, again after a restart',
    () async {
      daemon = SupervisedProcess(
        'daemon',
        readyLine: 'up',
        firstPause: const Duration(milliseconds: 50),
      );
      await run('echo not up; sleep 0.3; echo up; exec sleep 30');
      expect(daemon.isRunning, isTrue);
      expect(daemon.holdsItsPort, isFalse);
      await until(() => daemon.holdsItsPort);
      final first = daemon.pid!;
      Process.killPid(first, ProcessSignal.sigkill);
      await until(() => daemon.isRunning && daemon.pid != first);
      expect(daemon.holdsItsPort, isFalse);
      await until(() => daemon.holdsItsPort);
    },
  );

  test('the reason names the error line, not the last line', () async {
    await run('echo "Error: port taken" >&2; echo bye; exit 3');
    await until(() => daemon.failure != null);
    expect(daemon.failure, 'stopped with code 3: Error: port taken');
  });

  test('a program that cannot start is reported and tried again', () async {
    var changes = 0;
    daemon.onChange = () => changes++;
    await daemon.start('/nonexistent/daemon', const []);
    expect(daemon.failure, startsWith('could not start'));
    await until(() => changes > 1);
  });

  test('stopping ends it for good', () async {
    await run('exec sleep 30');
    final pid = daemon.pid!;
    await daemon.stop(grace: const Duration(seconds: 2));
    expect(isAlive(pid), isFalse);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(daemon.isRunning, isFalse);
    expect(daemon.failure, isNull);
  });

  test('stopping during the pause cancels the restart', () async {
    await run('exit 1');
    await until(() => daemon.failure != null);
    await daemon.stop(grace: const Duration(seconds: 1));
    await run('exec sleep 30');
    final pid = daemon.pid;
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(daemon.pid, pid, reason: 'the old restart must not start a second');
  });

  test('a daemon that ignores the request is killed after the grace', () async {
    await run('trap "" TERM; echo up; while :; do sleep 0.1; done');
    await Future<void>.delayed(const Duration(milliseconds: 200));
    final pid = daemon.pid!;
    await daemon.stop(grace: const Duration(milliseconds: 300));
    expect(isAlive(pid), isFalse);
  });

  test('closing its input is enough for a daemon that watches it', () async {
    await run('trap "" TERM; cat; exit 0');
    final pid = daemon.pid!;
    final watch = Stopwatch()..start();
    await daemon.stop(
      grace: const Duration(seconds: 4),
      beforeSignal: (process) async => process.stdin.close(),
    );
    expect(isAlive(pid), isFalse);
    expect(watch.elapsed, lessThan(const Duration(seconds: 2)));
  });
}
