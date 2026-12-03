import 'dart:convert';

import '../utils/memory_utils.dart';
import 'kb_storage.dart';
import 'memory_clock.dart';
import 'memory_deletion_service.dart';
import 'memory_reconcile.dart';

/// GOAL #2607 item 3: the offline-queue sync seam for ephemeral runners.
///
/// - [MemoryOpJournal] — the local, append-only write-through queue
///   (`queue/ops.jsonl`, gitignored): every store write/delete is
///   appended as an op right after the store write lands; a drain sends
///   them to the hosted backend at-least-once, and the backend's dedup
///   by id makes the effect exactly-once (the messaging 27.1 pattern).
///   A failed drain keeps the queue untouched — never a silent drop
///   (E1, E4, E5).
/// - [HostedMemoryBackend] — the transport interface the harness
///   implements (factory-token enrollment lives there; no new secrets).
/// - [MemorySyncEngine] — one sync pass: pull remote snapshot →
///   reconcile ([MemoryReconcile]) → apply decisions locally (observing
///   revisions into the clock) → push the journal.
class MemoryOp {
  final int seq;
  final String op; // upsert | delete
  final String type;
  final String id;
  final String content; // empty for delete
  final String fingerprint; // empty for delete
  final String ts;

  const MemoryOp({
    required this.seq,
    required this.op,
    required this.type,
    required this.id,
    required this.content,
    required this.fingerprint,
    required this.ts,
  });

  Map<String, Object?> toJson() => {
    'seq': seq,
    'op': op,
    'type': type,
    'id': id,
    'content': content,
    'fingerprint': fingerprint,
    'ts': ts,
  };

  static MemoryOp fromJson(Map<String, Object?> json) => MemoryOp(
    seq: json['seq'] as int? ?? 0,
    op: json['op'] as String? ?? '',
    type: json['type'] as String? ?? 'note',
    id: json['id'] as String? ?? '',
    content: json['content'] as String? ?? '',
    fingerprint: json['fingerprint'] as String? ?? '',
    ts: json['ts'] as String? ?? '',
  );

  String encode() => jsonEncode(toJson());

  static MemoryOp decode(String line) =>
      MemoryOp.fromJson(jsonDecode(line) as Map<String, Object?>);
}

/// The append-only offline queue. One JSON line per op; compaction
/// (clearing drained lines) happens only after a fully successful drain —
/// so a crash during drain just replays ops (at-least-once; the backend
/// dedups), and a partial drain requeues the undelivered remainder.
class MemoryOpJournal {
  MemoryOpJournal(this.storage);

  static const String journalFile = 'queue/ops.jsonl';

  final KbStorage storage;

  /// The pending ops in order. A torn tail line (crash mid-append) is
  /// skipped: the accompanying store write may not have landed either,
  /// and the next sync's pull reconciles the state anyway.
  Future<List<MemoryOp>> pending() async {
    final raw = await storage.readFile(journalFile);
    if (raw == null || raw.isEmpty) return const [];
    final ops = <MemoryOp>[];
    for (final line in raw.split('\n')) {
      if (line.trim().isEmpty) continue;
      try {
        ops.add(MemoryOp.decode(line));
      } catch (_) {}
    }
    return ops;
  }

  /// Appends an op (write-through: call immediately after the store write).
  Future<void> append(MemoryOp op) async {
    await storage.appendToFile(journalFile, '${op.encode()}\n');
  }

  /// Builds and appends an op for a store write/delete. [rev] is the
  /// logical revision the write was stamped with (0 for deletes, whose
  /// revision lives on the tombstone).
  Future<void> appendStoreWrite({
    required String op,
    required String type,
    required String id,
    String content = '',
    int rev = 0,
  }) async {
    final fp = content.isEmpty ? '' : memoryTextFingerprint(content);
    await append(
      MemoryOp(
        seq: rev,
        op: op,
        type: type,
        id: id,
        content: content,
        fingerprint: fp,
        ts: DateTime.now().toUtc().toIso8601String(),
      ),
    );
  }

  /// Replaces the queue after a fully successful drain.
  Future<void> clear() async {
    await storage.writeFile(journalFile, '');
  }

  /// Requeues [ops] after a partial drain — deduplicated by id, keeping
  /// the latest op per id (an upsert supersedes older ops for the same
  /// record; a delete must never be superseded by an older upsert, so a
  /// delete always wins the dedup).
  Future<void> requeue(List<MemoryOp> ops) async {
    final byId = <String, MemoryOp>{};
    for (final op in ops) {
      final existing = byId[op.id];
      if (existing == null ||
          op.op == 'delete' ||
          (existing.op != 'delete' && op.seq >= existing.seq)) {
        byId[op.id] = op;
      }
    }
    final lines = byId.values.map((o) => o.encode()).join('\n');
    await storage.writeFile(journalFile, lines.isEmpty ? '' : '$lines\n');
  }
}

/// Transport abstraction implemented by the harness over the hosted store.
abstract interface class HostedMemoryBackend {
  /// Remote records (rev + content) — [sinceCursor] 0 means everything;
  /// the cursor is the remote's own ordering handle (e.g. an updated-at
  /// watermark), opaque to this package.
  Future<List<ReconcileRecord>> pullRecords({int sinceCursor = 0});

  /// Remote tombstones (deletion facts), always the full set — tiny.
  Future<List<MemoryDeletion>> pullTombstones();

  /// Pushes queued ops at-least-once; the backend dedups by id (and by
  /// content fingerprint). Throws on failure — the engine keeps the queue.
  Future<void> pushOps(List<MemoryOp> ops);

  /// The remote's current logical clock value; the local clock observes
  /// it so future local writes order after remote writes (E7: no wall
  /// clocks, only logical order).
  Future<int> remoteClock();
}

/// Outcome of one sync pass (the E1/E5 status surface for the offline UI).
class MemorySyncResult {
  final bool ok;
  final String? error;
  final int appliedRemote;
  final int droppedTombstoned;
  final int conflictsResolved;
  final int pushedOps;
  final bool tombstonesApplied;

  const MemorySyncResult({
    required this.ok,
    this.error,
    required this.appliedRemote,
    required this.droppedTombstoned,
    required this.conflictsResolved,
    required this.pushedOps,
    required this.tombstonesApplied,
  });

  @override
  String toString() => ok
      ? 'sync: applied $appliedRemote remote, dropped $droppedTombstoned '
            'stale adds, resolved $conflictsResolved conflicts, pushed '
            '$pushedOps ops, applied tombstones: $tombstonesApplied'
      : 'sync failed: $error (queue kept — never a silent drop)';
}

/// Drives journal → backend → reconcile → apply. Storage-side only: the
/// harness supplies [HostedMemoryBackend] and schedules the passes.
class MemorySyncEngine {
  MemorySyncEngine(this.storage, {this.backend, MemoryClock? clock})
    : clock = clock ?? MemoryClock(storage),
      journal = MemoryOpJournal(storage),
      deletions = MemoryDeletionService(storage);

  final KbStorage storage;
  final MemoryClock clock;
  final MemoryOpJournal journal;
  final MemoryDeletionService deletions;
  final HostedMemoryBackend? backend;

  /// One sync pass. On any backend error the local queue is kept and the
  /// result carries the error (offline is never a silent drop).
  Future<MemorySyncResult> sync({int sinceCursor = 0}) async {
    final backend = this.backend;
    if (backend == null) {
      return const MemorySyncResult(
        ok: false,
        error: 'no hosted backend configured',
        appliedRemote: 0,
        droppedTombstoned: 0,
        conflictsResolved: 0,
        pushedOps: 0,
        tombstonesApplied: false,
      );
    }
    try {
      // Pull the remote snapshot.
      final remoteRecords = await backend.pullRecords(sinceCursor: sinceCursor);
      final remoteTombstones = await backend.pullTombstones();

      // Local snapshot.
      final localTombstones = await deletions.allDeletions();
      final local = (await listEntityBlobs(storage))
          .map(
            (b) => ReconcileRecord(
              id: b.id,
              type: b.type,
              rev: MemoryClock.revOf(b.content),
              fingerprint: memoryTextFingerprint(b.content),
              content: b.content,
            ),
          )
          .toList();

      // Decide + apply.
      final result = MemoryReconcile.reconcile(
        local: local,
        remote: remoteRecords,
        localTombstones: localTombstones,
        remoteTombstones: remoteTombstones,
      );
      var applied = 0;
      var dropped = 0;
      var conflicts = 0;
      for (final d in result.decisions) {
        switch (d.action) {
          case ReconcileAction.applyRemote:
            await _applyRemote(d.remote);
            applied++;
          case ReconcileAction.conflictResolved:
            conflicts++;
            if (d.winner?.id == d.remote.id) {
              await _applyRemote(d.remote);
            }
          case ReconcileAction.dropTombstoned:
            dropped++;
          case ReconcileAction.keepLocal:
          case ReconcileAction.duplicate:
            break;
        }
      }

      // Remote tombstones converge this replica to the deleted state
      // (applyExternalTombstone is idempotent per id+fingerprint).
      var tombstonesApplied = false;
      for (final t in remoteTombstones) {
        if (!await deletions.isDeleted(t.id)) {
          await deletions.applyExternalTombstone(
            id: t.id,
            type: t.type,
            fingerprint: t.fingerprint,
            text: t.text,
            deletedAt: t.deletedAt,
            deletedRev: t.deletedRev,
          );
          tombstonesApplied = true;
        }
      }

      // Push the journal (at-least-once; the backend dedups by id).
      final ops = await journal.pending();
      if (ops.isNotEmpty) {
        await backend.pushOps(ops);
        await journal.clear();
      }
      await clock.observe(await backend.remoteClock());

      return MemorySyncResult(
        ok: true,
        appliedRemote: applied,
        droppedTombstoned: dropped,
        conflictsResolved: conflicts,
        pushedOps: ops.length,
        tombstonesApplied: tombstonesApplied,
      );
    } catch (e) {
      return MemorySyncResult(
        ok: false,
        error: '$e',
        appliedRemote: 0,
        droppedTombstoned: 0,
        conflictsResolved: 0,
        pushedOps: 0,
        tombstonesApplied: false,
      );
    }
  }

  Future<void> _applyRemote(ReconcileRecord r) async {
    await storage.writeEntity(r.type, r.id, r.content);
    await clock.observe(r.rev);
  }
}
