import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/services/evm_tx_journal.dart';

const _from = '0x3333333333333333333333333333333333333333';
const _to = '0x4444444444444444444444444444444444444444';

void main() {
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('evm_journal_test');
  });

  tearDown(() async {
    if (directory.existsSync()) await directory.delete(recursive: true);
  });

  // The directory is captured by value: a write queued by one test can land
  // after the next test's setUp replaced [directory], and it must go to the
  // directory that journal was built for, not the current one.
  EvmTxJournal journal({int maxRecords = 500}) {
    final dir = directory;
    return EvmTxJournal(
      directory: () async => dir,
      clock: () => 1700000000000,
      maxRecords: maxRecords,
    );
  }

  File file() => File('${directory.path}/${EvmTxJournal.fileName}');

  test(
    'a record is in memory before the disk write and survives a reload',
    () async {
      final first = journal();
      first.record(
        chainKey: 'eth',
        hash: '0x11',
        kind: EvmTxKind.nativeSend,
        from: _from,
        to: _to,
        amountBaseUnits: '1000',
      );
      first.record(
        chainKey: 'base',
        hash: '0x22',
        kind: EvmTxKind.tokenSend,
        from: _from,
        to: _to,
        tokenAddress: _to,
      );

      // Newest first, and no await was needed before reading them.
      expect(first.records.map((r) => r.hash), ['0x22', '0x11']);
      expect(first.records.first.createdAt, 1700000000000);

      await first.flush();
      expect(file().existsSync(), isTrue);

      final reloaded = journal();
      await reloaded.load();
      expect(reloaded.records.map((r) => r.hash), ['0x22', '0x11']);
      expect(reloaded.records.last.amountBaseUnits, '1000');
      expect(reloaded.records.first.kind, EvmTxKind.tokenSend);
    },
  );

  test(
    'a retried broadcast is one entry, and a status never goes backwards',
    () {
      final j = journal();
      j.record(
        chainKey: 'eth',
        hash: '0xAB',
        kind: EvmTxKind.nativeSend,
        from: _from,
      );
      final confirmed = j.record(
        chainKey: 'eth',
        hash: '0xab',
        kind: EvmTxKind.nativeSend,
        from: _from,
        status: EvmTxStatus.confirmed,
      );
      expect(j.records, hasLength(1));
      expect(confirmed.status, EvmTxStatus.confirmed);

      // A later broadcast report (another endpoint accepting nothing new) must
      // not un-confirm the transaction.
      j.record(
        chainKey: 'eth',
        hash: '0xAB',
        kind: EvmTxKind.nativeSend,
        from: _from,
      );
      expect(j.records.single.status, EvmTxStatus.confirmed);
    },
  );

  test('the same hash on two chains is two entries', () {
    final j = journal();
    j.record(
      chainKey: 'eth',
      hash: '0x11',
      kind: EvmTxKind.nativeSend,
      from: _from,
    );
    j.record(
      chainKey: 'base',
      hash: '0x11',
      kind: EvmTxKind.nativeSend,
      from: _from,
    );
    expect(j.records, hasLength(2));
    expect(j.forChain('ETH'), hasLength(1));
    expect(j.forChain('base').single.chainKey, 'base');
  });

  test('markStatus updates a known hash only', () {
    final j = journal();
    j.record(
      chainKey: 'eth',
      hash: '0x11',
      kind: EvmTxKind.nativeSend,
      from: _from,
    );
    expect(j.markStatus('0x11', EvmTxStatus.confirmed), isTrue);
    expect(j.records.single.status, EvmTxStatus.confirmed);
    expect(
      j.markStatus('0x11', EvmTxStatus.failed, note: 'reorged out'),
      isTrue,
    );
    expect(j.records.single.status, EvmTxStatus.failed);
    expect(j.records.single.note, 'reorged out');
    expect(j.markStatus('0xdead', EvmTxStatus.confirmed), isFalse);
  });

  test('the journal keeps the newest maxRecords entries', () {
    final j = journal(maxRecords: 3);
    for (var i = 0; i < 5; i++) {
      j.record(
        chainKey: 'eth',
        hash: '0x0$i',
        kind: EvmTxKind.nativeSend,
        from: _from,
      );
    }
    expect(j.records, hasLength(3));
    expect(j.records.map((r) => r.hash), ['0x04', '0x03', '0x02']);
  });

  test('an entry links to its explorer when the chain has one', () {
    final j = journal();
    final eth = j.record(
      chainKey: 'eth',
      hash: '0x${'ab' * 32}',
      kind: EvmTxKind.nativeSend,
      from: _from,
    );
    expect(eth.explorerUrl, 'https://etherscan.io/tx/0x${'ab' * 32}');

    final tempo = j.record(
      chainKey: 'tempo',
      hash: '0x${'cd' * 32}',
      kind: EvmTxKind.nativeSend,
      from: _from,
    );
    expect(tempo.explorerUrl, isNull);
  });

  test('a corrupt journal reads as empty instead of failing a send', () async {
    await file().writeAsString('{not json');
    final j = journal();
    await j.load();
    expect(j.records, isEmpty);
    // Recording still works afterwards.
    j.record(
      chainKey: 'eth',
      hash: '0x11',
      kind: EvmTxKind.nativeSend,
      from: _from,
    );
    expect(j.records, hasLength(1));
  });

  test('load merges what was recorded before the file was read', () async {
    final seeded = journal();
    seeded.record(
      chainKey: 'eth',
      hash: '0xold',
      kind: EvmTxKind.nativeSend,
      from: _from,
    );
    await seeded.flush();

    final j = journal();
    j.record(
      chainKey: 'eth',
      hash: '0xnew',
      kind: EvmTxKind.nativeSend,
      from: _from,
    );
    await j.load();
    expect(j.records.map((r) => r.hash), ['0xnew', '0xold']);
  });

  test(
    'a new session appends to the saved file instead of overwriting it',
    () async {
      final previous = journal();
      previous.record(
        chainKey: 'eth',
        hash: '0xsaved',
        kind: EvmTxKind.nativeSend,
        from: _from,
      );
      await previous.flush();

      // Nothing calls load() at startup: the first record of the session is what
      // must read the file, or this session's single entry replaces the file.
      final next = journal();
      next.record(
        chainKey: 'base',
        hash: '0xfresh',
        kind: EvmTxKind.tokenSend,
        from: _from,
      );
      await next.flush();

      final reloaded = journal();
      await reloaded.load();
      expect(reloaded.records.map((r) => r.hash), ['0xfresh', '0xsaved']);
    },
  );

  test('a record read from the file keeps the better-known status', () async {
    final previous = journal();
    previous.record(
      chainKey: 'eth',
      hash: '0x11',
      kind: EvmTxKind.nativeSend,
      from: _from,
      status: EvmTxStatus.confirmed,
    );
    await previous.flush();

    final next = journal();
    next.record(
      chainKey: 'eth',
      hash: '0x11',
      kind: EvmTxKind.nativeSend,
      from: _from,
    );
    await next.flush();
    final reloaded = journal();
    await reloaded.load();
    expect(reloaded.records.single.status, EvmTxStatus.confirmed);
  });

  test('clear removes the file even when nothing loaded it first', () async {
    final previous = journal();
    previous.record(
      chainKey: 'eth',
      hash: '0xsaved',
      kind: EvmTxKind.nativeSend,
      from: _from,
    );
    await previous.flush();

    final next = journal();
    await next.clear();

    final reloaded = journal();
    await reloaded.load();
    expect(reloaded.records, isEmpty);
  });

  test('clear empties memory and the file', () async {
    final j = journal();
    j.record(
      chainKey: 'eth',
      hash: '0x11',
      kind: EvmTxKind.nativeSend,
      from: _from,
    );
    await j.clear();
    expect(j.records, isEmpty);
    final reloaded = journal();
    await reloaded.load();
    expect(reloaded.records, isEmpty);
  });

  test('an unreadable directory never throws from record', () async {
    final j = EvmTxJournal(
      directory: () async => throw const FileSystemException('no directory'),
      clock: () => 1,
    );
    final record = j.record(
      chainKey: 'eth',
      hash: '0x11',
      kind: EvmTxKind.nativeSend,
      from: _from,
    );
    expect(record.hash, '0x11');
    expect(j.records, hasLength(1));
    await j.flush();
  });
}
