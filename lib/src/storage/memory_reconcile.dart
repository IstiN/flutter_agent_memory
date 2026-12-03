/// GOAL #2607 items 1-2: the deterministic merge core for delete-vs-add
/// races and replica reconciliation.
///
/// Pure functions over snapshots — no I/O, no clocks (callers stamp and
/// observe revisions through [MemoryClock]); fully testable with fake
/// stores and injected values.
///
/// Semantics:
/// - A tombstone carries `deletedRev`; an add/update with
///   `rev <= deletedRev` is DROPPED (a stale add never resurrects a
///   deleted note — AC3).
/// - An add with `rev > deletedRev` is a genuinely new note (its id is
///   fresh anyway — ids are never reused).
/// - Same id, different revisions: higher rev wins; equal rev with equal
///   fingerprint is a duplicate; equal rev with different content is
///   resolved deterministically (greater fingerprint wins) and reported
///   as a resolved conflict — the hosted layer's next verdict may
///   overwrite via the usual mirror convergence.
/// - Tombstone sets merge by union of (id, fingerprint) keeping the max
///   `deletedRev`.
library;

import 'memory_deletion_service.dart';

/// Minimal snapshot of a record for reconciliation decisions.
class ReconcileRecord {
  final String id;
  final String type;

  /// Logical revision stamped at write time (0 for legacy records).
  final int rev;

  /// Content fingerprint (the store's dedup hash).
  final String fingerprint;

  /// Raw markdown content to apply when the record wins.
  final String content;

  const ReconcileRecord({
    required this.id,
    required this.type,
    required this.rev,
    required this.fingerprint,
    required this.content,
  });
}

/// What to do with a remote record during reconciliation.
enum ReconcileAction {
  /// Apply the remote record into the local store.
  applyRemote,

  /// Keep the local record (remote is older or identical).
  keepLocal,

  /// The remote record is a duplicate of identical local content.
  duplicate,

  /// Drop the remote record: a tombstone (local or remote) is at least as
  /// new — deletion wins, the add never resurrects (AC3).
  dropTombstoned,

  /// Both sides diverged at the same revision; resolved deterministically
  /// (greater fingerprint wins) and reported for audit.
  conflictResolved,
}

/// The decision for one remote record.
class ReconcileDecision {
  final ReconcileRecord remote;
  final ReconcileAction action;
  final ReconcileRecord? winner;

  const ReconcileDecision({
    required this.remote,
    required this.action,
    this.winner,
  });

  bool get applies =>
      action == ReconcileAction.applyRemote ||
      (action == ReconcileAction.conflictResolved && winner?.id == remote.id);
}

/// The full reconciliation outcome between two replica snapshots.
class ReconcileResult {
  final List<ReconcileDecision> decisions;

  /// Tombstones merged from both sides (max deletedRev per pair).
  final List<MemoryDeletion> mergedTombstones;

  const ReconcileResult({
    required this.decisions,
    required this.mergedTombstones,
  });

  Iterable<ReconcileDecision> get applyRemote =>
      decisions.where((d) => d.applies);

  Iterable<ReconcileDecision> get drops =>
      decisions.where((d) => d.action == ReconcileAction.dropTombstoned);

  Iterable<ReconcileDecision> get conflicts =>
      decisions.where((d) => d.action == ReconcileAction.conflictResolved);
}

/// The deterministic merge functions.
class MemoryReconcile {
  /// Decides what happens to every remote record against the local
  /// snapshot (records + tombstones). Local-only records are NOT decided
  /// here — the sync layer pushes them.
  static ReconcileResult reconcile({
    required List<ReconcileRecord> local,
    required List<ReconcileRecord> remote,
    required List<MemoryDeletion> localTombstones,
    required List<MemoryDeletion> remoteTombstones,
  }) {
    final tombstones = mergeTombstones(localTombstones, remoteTombstones);
    final tombstoneById = {for (final t in tombstones) t.id: t};
    final localById = {for (final r in local) r.id: r};
    final localFps = local.map((r) => r.fingerprint).toSet();

    final decisions = <ReconcileDecision>[];
    for (final r in remote) {
      // 1. Deletion wins over a stale add (AC3).
      final tombstone = tombstoneById[r.id];
      if (tombstone != null && r.rev <= tombstone.deletedRev) {
        decisions.add(
          ReconcileDecision(remote: r, action: ReconcileAction.dropTombstoned),
        );
        continue;
        // (rev > deletedRev falls through: a genuinely new record with a
        // reused id is impossible — ids are never reused — so it's an add.)
      }
      // 2. Same-content duplicate (at-least-once delivery → exactly-once
      //    effect: by id or by fingerprint).
      final localRecord = localById[r.id];
      if (localRecord != null) {
        if (localRecord.fingerprint == r.fingerprint) {
          decisions.add(
            ReconcileDecision(remote: r, action: ReconcileAction.duplicate),
          );
          continue;
        }
        // Divergent content: higher rev wins; equal rev is resolved by
        // the greater fingerprint (deterministic on both replicas).
        final remoteWins =
            r.rev > localRecord.rev ||
            (r.rev == localRecord.rev &&
                r.fingerprint.compareTo(localRecord.fingerprint) > 0);
        if (remoteWins) {
          decisions.add(
            ReconcileDecision(
              remote: r,
              action: r.rev == localRecord.rev
                  ? ReconcileAction.conflictResolved
                  : ReconcileAction.applyRemote,
              winner: r,
            ),
          );
        } else if (r.rev == localRecord.rev) {
          // Equal revision, divergent content: deterministic winner, but
          // the decision is a resolved conflict on both replicas — the
          // audit trail shows it (no silent last-writer-hides).
          decisions.add(
            ReconcileDecision(
              remote: r,
              action: ReconcileAction.conflictResolved,
              winner: localRecord,
            ),
          );
        } else {
          decisions.add(
            ReconcileDecision(
              remote: r,
              action: ReconcileAction.keepLocal,
              winner: localRecord,
            ),
          );
        }
        continue;
      }
      // 3. New to this replica: content fingerprint already present means
      //    the same text exists under another id — skip as duplicate.
      if (localFps.contains(r.fingerprint)) {
        decisions.add(
          ReconcileDecision(remote: r, action: ReconcileAction.duplicate),
        );
        continue;
      }
      decisions.add(
        ReconcileDecision(remote: r, action: ReconcileAction.applyRemote),
      );
    }

    return ReconcileResult(decisions: decisions, mergedTombstones: tombstones);
  }

  /// Union of two tombstone sets keyed by (id, fingerprint), keeping the
  /// max `deletedRev` per pair — merging can only strengthen a deletion.
  static List<MemoryDeletion> mergeTombstones(
    List<MemoryDeletion> a,
    List<MemoryDeletion> b,
  ) {
    final byKey = <String, MemoryDeletion>{};
    void add(MemoryDeletion d) {
      final key = '${d.id}|${d.fingerprint}';
      final existing = byKey[key];
      if (existing == null || d.deletedRev > existing.deletedRev) {
        byKey[key] = existing == null
            ? d
            : MemoryDeletion(
                seq: existing.seq > d.seq ? existing.seq : d.seq,
                id: existing.id,
                type: existing.type,
                fingerprint: existing.fingerprint,
                deletedAt: existing.deletedAt.compareTo(d.deletedAt) >= 0
                    ? existing.deletedAt
                    : d.deletedAt,
                text: existing.text.isNotEmpty ? existing.text : d.text,
                deletedRev: existing.deletedRev > d.deletedRev
                    ? existing.deletedRev
                    : d.deletedRev,
              );
      }
    }

    a.forEach(add);
    b.forEach(add);
    final list = byKey.values.toList()..sort((x, y) => x.id.compareTo(y.id));
    return list;
  }
}
