import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path_provider/path_provider.dart';

import '../utils/evm_explorer.dart';

/// What a journal entry was for. The wallet only records transactions it
/// actually broadcast, so every kind maps to one send path.
enum EvmTxKind {
  nativeSend,
  tokenSend,
  approve,
  revoke,
  htlcLock,
  htlcClaim,
  htlcRefund,
}

/// How far a journal entry got. A journal only knows what it saw: `broadcast`
/// means the node accepted the bytes, not that a block included them.
enum EvmTxStatus { broadcast, confirmed, failed }

/// One EVM transaction the wallet broadcast.
///
/// Only public data: hash, addresses, amounts in base units. No key material
/// and no calldata beyond the destination, so the file is safe to show and to
/// back up.
class EvmTxRecord {
  const EvmTxRecord({
    required this.id,
    required this.chainKey,
    required this.hash,
    required this.kind,
    required this.from,
    required this.createdAt,
    this.to,
    this.tokenAddress,
    this.amountBaseUnits,
    this.status = EvmTxStatus.broadcast,
    this.note,
  });

  final String id;

  /// Lowercase chain key, e.g. `eth`.
  final String chainKey;

  /// Transaction hash as the node returned it.
  final String hash;

  final EvmTxKind kind;

  /// EIP-55 address that signed.
  final String from;

  /// Recipient, token contract, or HTLC contract.
  final String? to;

  /// Token contract for an ERC20 transfer/approval, null for a native send.
  final String? tokenAddress;

  /// Amount in the asset's base units. A string because a uint256 does not fit
  /// in JSON numbers without losing precision.
  final String? amountBaseUnits;

  /// Milliseconds since epoch.
  final int createdAt;

  final EvmTxStatus status;

  final String? note;

  /// Explorer link for this transaction, or null when the chain has no known
  /// explorer or the hash is not a real one.
  String? get explorerUrl => EvmExplorer.txUrl(chainKey, hash);

  EvmTxRecord copyWith({EvmTxStatus? status, String? note}) => EvmTxRecord(
    id: id,
    chainKey: chainKey,
    hash: hash,
    kind: kind,
    from: from,
    to: to,
    tokenAddress: tokenAddress,
    amountBaseUnits: amountBaseUnits,
    createdAt: createdAt,
    status: status ?? this.status,
    note: note ?? this.note,
  );

  Map<String, dynamic> toJson() => {
    'id': id,
    'chainKey': chainKey,
    'hash': hash,
    'kind': kind.name,
    'from': from,
    if (to != null) 'to': to,
    if (tokenAddress != null) 'tokenAddress': tokenAddress,
    if (amountBaseUnits != null) 'amountBaseUnits': amountBaseUnits,
    'createdAt': createdAt,
    'status': status.name,
    if (note != null) 'note': note,
  };

  factory EvmTxRecord.fromJson(Map<String, dynamic> json) => EvmTxRecord(
    id: json['id'] as String? ?? '',
    chainKey: (json['chainKey'] as String? ?? '').toLowerCase(),
    hash: json['hash'] as String? ?? '',
    kind: EvmTxKind.values.firstWhere(
      (kind) => kind.name == json['kind'],
      orElse: () => EvmTxKind.nativeSend,
    ),
    from: json['from'] as String? ?? '',
    to: json['to'] as String?,
    tokenAddress: json['tokenAddress'] as String?,
    amountBaseUnits: json['amountBaseUnits']?.toString(),
    createdAt: (json['createdAt'] as num?)?.toInt() ?? 0,
    status: EvmTxStatus.values.firstWhere(
      (status) => status.name == json['status'],
      orElse: () => EvmTxStatus.broadcast,
    ),
    note: json['note'] as String?,
  );
}

/// A local log of the transactions this wallet broadcast, newest first.
///
/// It exists because a broadcast hash is the only durable receipt for a send
/// the app already handed to a node: the node, the pool endpoint and the app
/// process can all be gone before a block arrives, and without this the user
/// has nothing to paste into an explorer.
///
/// Two rules keep it from ever costing a transaction:
///
/// - [record] adds to memory and returns immediately, so it cannot fail or
///   delay a send that has already happened; the file write is queued behind
///   the previous one and its errors are swallowed.
/// - The first write reads the file if nothing has loaded yet. Without that a
///   new session (nothing calls [load] at startup) would replace the previous
///   session's journal with only its own first record.
/// - One hash is one entry. Retrying a broadcast across endpoints produces the
///   same hash, so a retry does not double-count a send.
class EvmTxJournal {
  EvmTxJournal({
    Future<Directory> Function()? directory,
    this.maxRecords = 500,
    int Function()? clock,
  }) : _directory = directory ?? getApplicationSupportDirectory,
       _clock = clock ?? (() => DateTime.now().millisecondsSinceEpoch);

  /// The process-wide journal the send paths write to.
  ///
  /// Mutable so a test can point it at a temporary directory; nothing else
  /// should replace it.
  static EvmTxJournal instance = EvmTxJournal();

  static const fileName = 'fuego_evm_tx_journal.json';

  /// Entries kept before the oldest are dropped. A journal is a receipt list,
  /// not a ledger.
  final int maxRecords;

  final Future<Directory> Function() _directory;
  final int Function() _clock;

  final List<EvmTxRecord> _records = [];
  bool _loaded = false;
  Future<void>? _loadFuture;
  Future<void> _writes = Future.value();

  List<EvmTxRecord> get records => List.unmodifiable(_records);

  /// Read the file once. Safe to call repeatedly and safe to skip: [record]
  /// works before it and [load] merges what is already in memory.
  Future<void> load() {
    if (_loaded) return Future.value();
    return _loadFuture ??= _read();
  }

  Future<void> _read() async {
    try {
      final file = File('${(await _directory()).path}/$fileName');
      final decoded = json.decode(await file.readAsString());
      if (decoded is List<dynamic>) {
        for (final raw in decoded) {
          if (raw is! Map<String, dynamic>) continue;
          final record = EvmTxRecord.fromJson(raw);
          if (record.hash.isEmpty) continue;
          // Already in memory because a send was recorded before the file was
          // read: keep the better-known status instead of dropping the file's.
          final existing = _indexOf(record.chainKey, record.hash);
          if (existing >= 0) {
            final current = _records[existing];
            if (record.status != EvmTxStatus.broadcast || record.note != null) {
              _records[existing] = current.copyWith(
                status: record.status == EvmTxStatus.broadcast
                    ? current.status
                    : record.status,
                note: current.note ?? record.note,
              );
            }
            continue;
          }
          _records.add(record);
        }
      }
    } on FileSystemException {
      // Missing or unreadable: an empty journal is the honest state.
    } on FormatException {
      // A truncated or hand-edited file must not stop the wallet.
    } on TypeError {
      // Same: wrong-shaped JSON.
    } finally {
      _loaded = true;
      _loadFuture = null;
      _trim();
    }
  }

  /// Log a broadcast. Never throws and never waits on the disk.
  ///
  /// Returns the stored entry, which is the existing one when this hash was
  /// already logged (a broadcast retried on another endpoint).
  EvmTxRecord record({
    required String chainKey,
    required String hash,
    required EvmTxKind kind,
    required String from,
    String? to,
    String? tokenAddress,
    String? amountBaseUnits,
    String? note,
    EvmTxStatus status = EvmTxStatus.broadcast,
  }) {
    final chain = chainKey.trim().toLowerCase();
    final existing = _indexOf(chain, hash);
    if (existing >= 0) {
      final current = _records[existing];
      // A later call knows more than the first: a confirmed status replaces
      // "broadcast", a note fills a blank one, nothing is ever downgraded.
      final next = current.copyWith(
        status: _stronger(current.status, status),
        note: current.note ?? note,
      );
      if (next.status != current.status || next.note != current.note) {
        _records[existing] = next;
        _persist();
      }
      return next;
    }
    final entry = EvmTxRecord(
      id: _newId(),
      chainKey: chain,
      hash: hash.trim(),
      kind: kind,
      from: from.trim(),
      to: to,
      tokenAddress: tokenAddress,
      amountBaseUnits: amountBaseUnits,
      createdAt: _clock(),
      status: status,
      note: note,
    );
    _records.insert(0, entry);
    _trim();
    _persist();
    return entry;
  }

  /// Update the status of a logged transaction. A hash that was never logged
  /// is ignored: this is a record of what the wallet did, not chain state.
  bool markStatus(
    String hash,
    EvmTxStatus status, {
    String? chainKey,
    String? note,
  }) {
    final chain = chainKey?.trim().toLowerCase();
    for (var i = 0; i < _records.length; i++) {
      final record = _records[i];
      if (record.hash.toLowerCase() != hash.trim().toLowerCase()) continue;
      if (chain != null && record.chainKey != chain) continue;
      _records[i] = record.copyWith(
        status: _stronger(record.status, status),
        note: note ?? record.note,
      );
      _persist();
      return true;
    }
    return false;
  }

  List<EvmTxRecord> forChain(String chainKey) {
    final chain = chainKey.trim().toLowerCase();
    return List.unmodifiable(
      _records.where((record) => record.chainKey == chain),
    );
  }

  /// Wait for queued file writes. Only tests need this.
  Future<void> flush() => _writes;

  /// Drop everything, in memory and on disk.
  Future<void> clear() async {
    // Read first, so the queued write does not load the old entries back in
    // between the clear and the write.
    await load();
    _records.clear();
    _persist();
    await flush();
  }

  /// Test seam: forget loaded state so a fresh directory is read.
  void resetForTest() {
    _records.clear();
    _loaded = false;
    _loadFuture = null;
    _writes = Future.value();
  }

  void _persist() {
    _writes = _writes
        .then((_) => load())
        .then((_) => _write())
        .catchError((Object _) {});
  }

  Future<void> _write() async {
    final file = File('${(await _directory()).path}/$fileName');
    final temporary = File('${file.path}.tmp');
    await temporary.writeAsString(
      json.encode(_records.map((record) => record.toJson()).toList()),
      flush: true,
    );
    await temporary.rename(file.path);
  }

  void _trim() {
    if (_records.length <= maxRecords) return;
    _records.removeRange(maxRecords, _records.length);
  }

  int _indexOf(String chain, String hash) {
    final wanted = hash.trim().toLowerCase();
    for (var i = 0; i < _records.length; i++) {
      if (_records[i].chainKey == chain &&
          _records[i].hash.toLowerCase() == wanted) {
        return i;
      }
    }
    return -1;
  }

  /// A later, more specific report wins — including `confirmed` to `failed`, a
  /// reorg that drops a transaction that had landed, and `failed` back to
  /// `confirmed`, a transaction that was only absent from this endpoint's
  /// mempool. Only a bare `broadcast` report never overwrites what is known:
  /// the retried endpoint that finally accepted the bytes has nothing new to
  /// say about whether a block took them.
  static EvmTxStatus _stronger(EvmTxStatus current, EvmTxStatus next) {
    if (next == EvmTxStatus.broadcast) return current;
    return next;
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
