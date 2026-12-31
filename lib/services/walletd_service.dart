import 'dart:isolate';

import '../ffi/fuego_native.dart';

/// The wallet service built into the app. Every call returns its JSON reply.
abstract interface class WalletdService {
  Future<Map<String, dynamic>> start(Map<String, Object?> config);
  Future<Map<String, dynamic>> status();
  Future<Map<String, dynamic>> relisten();
  Future<Map<String, dynamic>> stop(Duration wait);
}

/// [WalletdService] in `libfuego_ffi`. Calls block their isolate, so each runs
/// in a helper one; the service is one per process, so all of them reach it.
class FfiWalletdService implements WalletdService {
  const FfiWalletdService();

  @override
  Future<Map<String, dynamic>> start(Map<String, Object?> config) =>
      Isolate.run(() => FuegoNative().walletdStart(config));

  @override
  Future<Map<String, dynamic>> status() =>
      Isolate.run(() => FuegoNative().walletdStatus());

  @override
  Future<Map<String, dynamic>> relisten() =>
      Isolate.run(() => FuegoNative().walletdRelisten());

  @override
  Future<Map<String, dynamic>> stop(Duration wait) {
    final millis = wait.inMilliseconds;
    return Isolate.run(() => FuegoNative().walletdStop(millis));
  }
}
