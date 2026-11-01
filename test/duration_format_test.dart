import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/utils/duration_format.dart';

void main() {
  group('formatDuration', () {
    test('mainnet 6-epoch CD (5400 blocks at 480 s)', () {
      expect(formatDuration(5400 * 480), '30 days');
    });

    test('testnet 6-epoch CD (60 blocks at 10 s)', () {
      expect(formatDuration(60 * 10), '10 minutes');
    });

    test('testnet block time is not rounded down to zero', () {
      expect(formatDuration(10), '10 seconds');
    });

    test('hours', () {
      expect(formatDuration(3 * 3600), '3 hours');
    });
  });

  group('formatDurationShort', () {
    test('sub-minute', () => expect(formatDurationShort(45), '45s'));
    test('minutes', () => expect(formatDurationShort(600), '10m'));
    test('hours', () => expect(formatDurationShort(3 * 3600), '3h'));
    test('days', () => expect(formatDurationShort(5 * 86400), '5d'));
    test('thirty days stays in days', () {
      expect(formatDurationShort(30 * 86400), '30d');
    });
    test('months', () {
      expect(formatDurationShort(90 * 86400), '3mo');
    });
  });
}
