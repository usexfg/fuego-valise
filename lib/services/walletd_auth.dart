import 'package:dio/dio.dart';

/// Bearer token holder for the wallet service's HTTP API.
///
/// The service makes a new token for each start and hands it over through FFI.
/// It lives in memory only and is sent to loopback only.
class WalletdAuth {
  WalletdAuth._();

  static String? _token;

  /// The token, or null while the service is not running.
  static String? get token => _token;

  static bool get hasToken => (_token ?? '').isNotEmpty;

  static void use(String? token) => _token = token;

  /// Headers to merge into a request. Empty when no token is available.
  static Map<String, String> headers() {
    final t = _token;
    if (t == null || t.isEmpty) return const {};
    return {'Authorization': 'Bearer $t'};
  }

  /// Headers for a request that is known to target the local walletd.
  static Map<String, String> headersForWallet() => headers();

  /// Headers for a request whose target host is [host].
  ///
  /// The bearer token authorises the local wallet API. It must never leave the
  /// machine: in remote mode `host` is a third-party seed node, and posting
  /// this header there hands that node the key to `open_wallet`, spending and
  /// `close_wallet` on the local walletd — strictly worse than having no token
  /// at all. Only loopback gets the header.
  static Map<String, String> headersForHost(String host) {
    final h = host.trim().toLowerCase();
    final loopback =
        h == '127.0.0.1' || h == 'localhost' || h == '::1' || h == '0.0.0.0';
    return loopback ? headers() : const {};
  }

  /// Dio interceptor applying the token to loopback requests only.
  ///
  /// Host-aware rather than unconditional: the same client is also used to
  /// reach the chain daemon, which in remote mode is a third-party seed node.
  /// Attaching there would leak the wallet API key off the machine.
  static Interceptor interceptor() => InterceptorsWrapper(
    onRequest: (options, handler) {
      final host = options.uri.host;
      if (host.isNotEmpty) options.headers.addAll(headersForHost(host));
      handler.next(options);
    },
  );

  /// A Dio instance that presents the token on every request. Use this instead
  /// of `Dio(...)` in a constructor initializer list, where a cascade is not
  /// allowed mid-list.
  static Dio dio(BaseOptions options) =>
      Dio(options)..interceptors.add(interceptor());
}
