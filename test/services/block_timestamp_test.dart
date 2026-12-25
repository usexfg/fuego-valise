import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:fuego/core/daemon_client.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

FuegoDaemonClient _daemon(Map<String, dynamic> reply) => FuegoDaemonClient(
  client: MockClient((request) async {
    final body = jsonDecode(request.body) as Map<String, dynamic>;
    expect(body['method'], 'getblockheaderbyheight');
    expect(body['params'], {'height': 1111111});
    return http.Response(jsonEncode(reply), 200);
  }),
);

void main() {
  test('reads the header time', () async {
    final daemon = _daemon({
      'result': {
        'block_header': {'timestamp': 1790000000},
        'status': 'OK',
      },
    });
    expect(await daemon.getBlockTimestamp(1111111), 1790000000);
  });

  test('an unmined height or an empty header throws', () async {
    for (final reply in [
      {
        'error': {'code': -2, 'message': 'To big height'},
      },
      {'result': <String, dynamic>{}},
    ]) {
      await expectLater(
        _daemon(reply).getBlockTimestamp(1111111),
        throwsA(isA<Exception>()),
      );
    }
  });
}
