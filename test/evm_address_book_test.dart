import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/services/evm_address_book.dart';

/// A lowercase address: saving it must store its EIP-55 form.
const _lower = '0x5aaeb6053f3e94c9b9a09f33669435e7ef1beaed';

/// The same address in its EIP-55 form, which is what saving [_lower] stores
/// and what a second save has to be recognised as.
const _checksummed = '0x5aAeb6053F3E94C9b9A09f33669435E7Ef1BeAed';
const _other = '0xfb6916095ca1df60bb79ce92ce3ea74c37c5d359';
const _third = '0xdbf03b407c01e7cd3cbea99509d93f8dddc8c6fb';

void main() {
  late Directory directory;

  setUp(() async {
    directory = await Directory.systemTemp.createTemp('evm_book_test');
  });

  tearDown(() async {
    if (directory.existsSync()) await directory.delete(recursive: true);
  });

  // Captured by value: a queued write from an earlier test must not land in
  // the directory this test's setUp just created.
  EvmAddressBook book() {
    final dir = directory;
    return EvmAddressBook(directory: () async => dir, clock: () => 42);
  }

  File file() => File('${directory.path}/${EvmAddressBook.fileName}');

  test('saving stores the checksummed address and survives a reload', () async {
    final first = book();
    final entry = await first.add(name: '  Treasury  ', address: _lower);

    expect(entry.name, 'Treasury');
    expect(entry.address, _checksummed);
    expect(entry.address, hasLength(42));
    expect(first.suggestionsFor('eth').single.id, entry.id);

    final reloaded = book();
    await reloaded.load();
    expect(reloaded.entries.single.name, 'Treasury');
    expect(reloaded.findByAddress(_checksummed), isNotNull);
    expect(reloaded.findByAddress(_lower), isNotNull);
  });

  test('the same address cannot be saved twice', () async {
    final b = book();
    await b.add(name: 'Treasury', address: _lower);
    await expectLater(
      b.add(name: 'Treasury again', address: _checksummed),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('Treasury already uses'),
        ),
      ),
    );
    expect(b.entries, hasLength(1));
  });

  test('invalid input is refused before anything is written', () async {
    final b = book();
    await expectLater(
      b.add(name: '   ', address: _lower),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      b.add(name: 'x' * (EvmAddressBook.maxNameLength + 1), address: _lower),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      b.add(name: 'Treasury', address: '0x1234'),
      throwsA(isA<ArgumentError>()),
    );
    await expectLater(
      b.add(name: 'Treasury', address: _lower, chainKey: 'btc'),
      throwsA(isA<ArgumentError>()),
    );
    expect(b.entries, isEmpty);
    expect(file().existsSync(), isFalse);
  });

  test('suggestions put this chain first, then any-chain entries', () async {
    final b = book();
    await b.add(name: 'Anywhere', address: _lower);
    await b.add(name: 'On Base', address: _other, chainKey: 'base');
    await b.add(name: 'On ETH', address: _third, chainKey: 'eth');

    expect(b.suggestionsFor('eth').map((e) => e.name), ['On ETH', 'Anywhere']);
    expect(b.suggestionsFor('base').map((e) => e.name), [
      'On Base',
      'Anywhere',
    ]);
    // A chain-specific entry is not offered on a different chain.
    expect(b.suggestionsFor('arb').map((e) => e.name), ['Anywhere']);
  });

  test('rename keeps the address; remove deletes the entry', () async {
    final b = book();
    final entry = await b.add(name: 'Treasury', address: _lower);
    final renamed = await b.rename(entry.id, 'Cold storage');
    expect(renamed.address, entry.address);
    expect(renamed.name, 'Cold storage');

    await expectLater(b.rename('missing', 'x'), throwsA(isA<StateError>()));

    await b.remove(entry.id);
    expect(b.entries, isEmpty);
    // Removing something already gone is a no-op, not an error.
    await b.remove(entry.id);

    final reloaded = book();
    await reloaded.load();
    expect(reloaded.entries, isEmpty);
  });

  test('a corrupt file reads as an empty book', () async {
    await file().writeAsString('{oops');
    final b = book();
    await b.load();
    expect(b.entries, isEmpty);
    final entry = await b.add(name: 'Treasury', address: _lower);
    expect(b.findByAddress(entry.address), isNotNull);
  });

  test('entries without a usable address are dropped on load', () async {
    await file().writeAsString(
      '{"entries":['
      '{"id":"a","name":"Good","address":"$_lower","createdAt":1},'
      '{"id":"b","name":"Bad","address":"0x1234","createdAt":1},'
      '{"id":"","name":"No id","address":"$_other","createdAt":1},'
      '{"id":"c","name":"","address":"$_other","createdAt":1}'
      ']}',
    );
    final b = book();
    await b.load();
    expect(b.entries.map((e) => e.name), ['Good']);
  });
}
