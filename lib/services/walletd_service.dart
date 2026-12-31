import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:ffi/ffi.dart';

/// The wallet service built into the app. Every call returns its JSON reply.
abstract interface class WalletdService {
  Future<Map<String, dynamic>> start(Map<String, Object?> config);
  Future<Map<String, dynamic>> status();
  Future<Map<String, dynamic>> relisten();
  Future<Map<String, dynamic>> stop(Duration wait);
}

typedef _Call = Pointer<Utf8> Function();
typedef _StartCall = Pointer<Utf8> Function(Pointer<Utf8>);
typedef _StopNative = Pointer<Utf8> Function(Uint64);
typedef _StopCall = Pointer<Utf8> Function(int);
typedef _FreeNative = Void Function(Pointer<Utf8>);
typedef _FreeCall = void Function(Pointer<Utf8>);

/// [WalletdService] in `libfuego_ffi`. Calls run off the UI thread; the
/// service itself is one per process, so any isolate reaches the same one.
class FfiWalletdService implements WalletdService {
  const FfiWalletdService();

  @override
  Future<Map<String, dynamic>> start(Map<String, Object?> config) {
    final json = jsonEncode(config);
    return Isolate.run(() {
      final library = _open();
      final input = json.toNativeUtf8();
      try {
        final call = library.lookupFunction<_StartCall, _StartCall>(
          'fuego_walletd_start',
        );
        return _read(library, call(input));
      } finally {
        malloc.free(input);
      }
    });
  }

  @override
  Future<Map<String, dynamic>> status() => _invoke('fuego_walletd_status');

  @override
  Future<Map<String, dynamic>> relisten() => _invoke('fuego_walletd_relisten');

  @override
  Future<Map<String, dynamic>> stop(Duration wait) {
    final millis = wait.inMilliseconds;
    return Isolate.run(() {
      final library = _open();
      final call = library.lookupFunction<_StopNative, _StopCall>(
        'fuego_walletd_stop',
      );
      return _read(library, call(millis));
    });
  }

  static Future<Map<String, dynamic>> _invoke(String symbol) => Isolate.run(() {
    final library = _open();
    return _read(library, library.lookupFunction<_Call, _Call>(symbol)());
  });

  static DynamicLibrary _open() {
    if (Platform.isIOS) return DynamicLibrary.process();
    if (Platform.isWindows) return DynamicLibrary.open('fuego_ffi.dll');
    if (Platform.isAndroid) return DynamicLibrary.open('libfuego_ffi.so');
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final name = Platform.isMacOS ? 'libfuego_ffi.dylib' : 'libfuego_ffi.so';
    final bundled = Platform.isMacOS
        ? '$exeDir/../Frameworks/$name'
        : '$exeDir/lib/$name';
    return DynamicLibrary.open(File(bundled).existsSync() ? bundled : name);
  }

  static Map<String, dynamic> _read(DynamicLibrary library, Pointer<Utf8> ptr) {
    if (ptr == nullptr) return {'ok': false, 'error': 'no reply'};
    final json = ptr.toDartString();
    library.lookupFunction<_FreeNative, _FreeCall>('fuego_string_free')(ptr);
    return jsonDecode(json) as Map<String, dynamic>;
  }
}
