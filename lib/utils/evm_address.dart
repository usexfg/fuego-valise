import 'package:web3dart/web3dart.dart';

/// EIP-55 checksummed form of [input], or null when it is not a 20-byte
/// address.
///
/// Every address the app stores, copies or shows goes through this: a mixed-case
/// address with the wrong checksum is a typo that a plain hex check cannot see.
String? checksumEvmAddress(String input) {
  final trimmed = input.trim();
  if (!RegExp(r'^0x[0-9a-fA-F]{40}$').hasMatch(trimmed)) return null;
  try {
    return EthereumAddress.fromHex(trimmed).hexEip55;
  } on Object {
    return null;
  }
}

bool isValidEvmAddress(String input) => checksumEvmAddress(input) != null;
