import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path_provider/path_provider.dart';

import '../models/chain_registry.g.dart';
import '../utils/evm_address.dart';

/// One saved recipient.
///
/// [chainKey] is advisory: an EVM address is the same on every chain, so an
/// entry with no chain is offered everywhere and one with a chain is offered
/// there first. Nothing is ever hidden because of it.
class AddressBookEntry {
  const AddressBookEntry({
    required this.id,
    required this.name,
    required this.address,
    required this.createdAt,
    this.chainKey,
    this.note,
  });

  final String id;
  final String name;

  /// EIP-55 checksummed address.
  final String address;

  /// Chain the address was saved for, or null for any EVM chain.
  final String? chainKey;

  final String? note;

  /// Milliseconds since epoch.
  final int createdAt;

  AddressBookEntry copyWith({String? name, String? note, String? chainKey}) =>
      AddressBookEntry(
        id: id,
        name: name ?? this.name,
        address: address,
        chainKey: chainKey ?? this.chainKey,
        note: note ?? this.note,
        createdAt: createdAt,
      );

  Map<String, dynamic> toJson() => {
    'id': id,
    'name': name,
    'address': address,
    if (chainKey != null) 'chainKey': chainKey,
    if (note != null) 'note': note,
    'createdAt': createdAt,
  };

  factory AddressBookEntry.fromJson(Map<String, dynamic> json) =>
      AddressBookEntry(
        id: json['id'] as String? ?? '',
        name: json['name'] as String? ?? '',
        address: json['address'] as String? ?? '',
        chainKey: (json['chainKey'] as String?)?.toLowerCase(),
        note: json['note'] as String?,
        createdAt: (json['createdAt'] as num?)?.toInt() ?? 0,
      );
}

/// Saved recipients for EVM sends, so a repeat transfer is a name, not a
/// 42-character string typed from memory.
///
/// - The address is stored EIP-55 checksummed and compared case-insensitively,
///   so the same account cannot be saved twice and cannot be silently mistyped.
/// - A name is required: an unnamed entry is no easier to pick than the raw
///   address.
/// - The file holds public addresses only. It is world-readable data, so it is
///   not kept in secure storage (that would need a prompt on every read for no
///   secrecy gain).
class EvmAddressBook {
  EvmAddressBook({
    Future<Directory> Function()? directory,
    int Function()? clock,
  }) : _directory = directory ?? getApplicationSupportDirectory,
       _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);

  /// The process-wide address book the send UI reads.
  ///
  /// Mutable so a test can point it at a temporary directory.
  static EvmAddressBook instance = EvmAddressBook();

  static const fileName = 'fuego_evm_address_book.json';

  /// Longest accepted name. Long enough for a label, short enough to render.
  static const maxNameLength = 64;

  final Future<Directory> Function() _directory;
  final int Function() _clock;

  final List<AddressBookEntry> _entries = [];
  bool _loaded = false;
  Future<void>? _loadFuture;

  List<AddressBookEntry> get entries => List.unmodifiable(_entries);

  Future<void> load() {
    if (_loaded) return Future.value();
    return _loadFuture ??= _read();
  }

  Future<void> _read() async {
    try {
      final file = File('${(await _directory()).path}/$fileName');
      final decoded = json.decode(await file.readAsString());
      final list = decoded is Map<String, dynamic>
          ? decoded['entries']
          : decoded;
      if (list is List<dynamic>) {
        for (final raw in list) {
          if (raw is! Map<String, dynamic>) continue;
          final entry = AddressBookEntry.fromJson(raw);
          if (entry.id.isEmpty || entry.name.isEmpty) continue;
          if (checksumEvmAddress(entry.address) == null) continue;
          if (findByAddress(entry.address) != null) continue;
          _entries.add(entry);
        }
      }
    } on FileSystemException {
      // First run: an empty book.
    } on FormatException {
      // Corrupt file: an empty book, never a crash on the send screen.
    } on TypeError {
      // Same.
    } finally {
      _loaded = true;
      _loadFuture = null;
    }
  }

  /// The saved entry for [address], ignoring case and checksum casing.
  AddressBookEntry? findByAddress(String address) {
    final wanted = address.trim().toLowerCase();
    if (wanted.isEmpty) return null;
    for (final entry in _entries) {
      if (entry.address.toLowerCase() == wanted) return entry;
    }
    return null;
  }

  AddressBookEntry? findById(String id) {
    for (final entry in _entries) {
      if (entry.id == id) return entry;
    }
    return null;
  }

  /// Save [address] under [name].
  ///
  /// Throws [ArgumentError] for an invalid address, an empty or over-long
  /// name, an unsupported chain, or an address that is already saved.
  Future<AddressBookEntry> add({
    required String name,
    required String address,
    String? chainKey,
    String? note,
  }) async {
    await load();
    final label = _validName(name);
    final checksummed = checksumEvmAddress(address);
    if (checksummed == null) {
      throw ArgumentError('Not an EVM address: $address');
    }
    final existing = findByAddress(checksummed);
    if (existing != null) {
      throw ArgumentError('${existing.name} already uses $checksummed');
    }
    final chain = _validChain(chainKey);
    final entry = AddressBookEntry(
      id: _newId(),
      name: label,
      address: checksummed,
      chainKey: chain,
      note: _trimmedOrNull(note),
      createdAt: _clock(),
    );
    _entries.insert(0, entry);
    try {
      await _save();
    } catch (_) {
      _entries.remove(entry);
      rethrow;
    }
    return entry;
  }

  /// Rename a saved entry. The address is immutable: changing it would make
  /// the name mean something else.
  Future<AddressBookEntry> rename(String id, String name) async {
    await load();
    final label = _validName(name);
    final index = _entries.indexWhere((entry) => entry.id == id);
    if (index == -1) throw StateError('Address book entry not found');
    final previous = _entries[index];
    final updated = previous.copyWith(name: label);
    _entries[index] = updated;
    try {
      await _save();
    } catch (_) {
      _entries[index] = previous;
      rethrow;
    }
    return updated;
  }

  Future<void> remove(String id) async {
    await load();
    final index = _entries.indexWhere((entry) => entry.id == id);
    if (index == -1) return;
    final removed = _entries.removeAt(index);
    try {
      await _save();
    } catch (_) {
      _entries.insert(index, removed);
      rethrow;
    }
  }

  /// Entries to offer for [chainKey]: chain-specific first, then the ones that
  /// apply anywhere. An empty book returns nothing.
  List<AddressBookEntry> suggestionsFor(String chainKey) {
    final chain = chainKey.trim().toLowerCase();
    final forChain = <AddressBookEntry>[];
    final anywhere = <AddressBookEntry>[];
    for (final entry in _entries) {
      if (entry.chainKey == null) {
        anywhere.add(entry);
      } else if (entry.chainKey == chain) {
        forChain.add(entry);
      }
    }
    return List.unmodifiable([...forChain, ...anywhere]);
  }

  void resetForTest() {
    _entries.clear();
    _loaded = false;
    _loadFuture = null;
  }

  Future<void> _save() async {
    final file = File('${(await _directory()).path}/$fileName');
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(
      json.encode({
        'entries': _entries.map((entry) => entry.toJson()).toList(),
      }),
      flush: true,
    );
    await temporary.rename(file.path);
  }

  static String _validName(String name) {
    final label = name.trim();
    if (label.isEmpty) throw ArgumentError('A recipient needs a name');
    if (label.length > maxNameLength) {
      throw ArgumentError(
        'A recipient name is at most $maxNameLength characters',
      );
    }
    return label;
  }

  static String? _validChain(String? chainKey) {
    final key = chainKey?.trim().toLowerCase();
    if (key == null || key.isEmpty) return null;
    final chain = kChainByKey[key];
    if (chain == null || chain.family != 'evm') {
      throw ArgumentError('Not an EVM chain: $chainKey');
    }
    return key;
  }

  static String? _trimmedOrNull(String? value) {
    final trimmed = value?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }

  static String _newId() {
    final random = Random.secure();
    final entropy = List<String>.generate(
      8,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    return '${DateTime.now().microsecondsSinceEpoch}_$entropy';
  }
}
