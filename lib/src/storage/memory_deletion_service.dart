import 'dart:async';

import '../utils/memory_utils.dart';
import 'kb_file_parser.dart';
import 'kb_graph_builder.dart';
import 'kb_storage.dart';
import 'memory/memory_revision_service.dart';
import 'memory_repo.dart';
import 'memory_tombstone_store.dart';

export 'memory_tombstone_store.dart' show MemoryDeletion, typeFromId;

/// Outcome of a delete operation.
///
/// [deletedIds] lists the record ids that were actually removed; it is empty
/// when nothing matched (delete operations are idempotent).
class MemoryDeleteResult {
  final List<String> deletedIds;

  const MemoryDeleteResult(this.deletedIds);

  /// True when at least one record was removed.
  bool get deleted => deletedIds.isNotEmpty;

  @override
  String toString() => 'MemoryDeleteResult(${deletedIds.join(', ')})';
}

/// Safe deletion of memory records shared by several agent processes.
///
/// Deleting a record through this service does three things:
///
/// 1. Removes the entity — on git-backed storages implementing
///    [KbTombstoneCapable] (the file backend does) the file is rewritten
///    in place as a tombstone instead of being unlinked, so a delete can
///    never produce a git delete/modify conflict: both sides of a merge
///    only ever modify files. Other backends fall back to a physical
///    delete. In both cases [KbStorage.readEntity] reports the entity as
///    absent afterwards.
/// 2. Appends a tombstone entry to `DELETIONS.md` and a deterministic
///    per-note record under `deleted/` (see [MemoryTombstoneStore]) so
///    capture-time deduplication can keep deleted garbage from being
///    re-added by another process working from the same transcript.
/// 3. Bumps the MEMORY.md revision generation, so a consolidation running
///    concurrently in another process fails its conditional write instead
///    of resurrecting the deleted record in the summary.
///
/// Tombstone files accumulate until [purgeTombstones] runs during a
/// maintenance window; the `deleted/` record files (and the legacy ledger)
/// keep the history, so purging never loses the fact that a record was
/// deleted.
///
/// The authoritative, conflict-free deletion record lives in the
/// `deleted/` directory: one small deterministic file per deleted record
/// (`<id>_<fingerprint8>.md`). Recording a deletion is only ever a file
/// creation — two branches deleting the same record produce the identical
/// file, and different deletions are independent files — so concurrent
/// agents in different git branches can never conflict, and consolidation
/// progress is a local set difference against `.last_deletions` rather
/// than a shared cursor.
class MemoryDeletionService {
  final KbStorage storage;
  final KBFileParser parser;
  final MemoryRevisionService revision;
  final int maxLedgerEntries;

  /// Legacy ledger and per-record tombstone directory names.
  static const String ledgerFile = MemoryTombstoneStore.ledgerFile;
  static const String deletedDir = MemoryTombstoneStore.deletedDir;

  /// Local, gitignored marker listing the fingerprints whose deletions the
  /// local consolidation has already been warned about (set difference for
  /// [unprocessedDeletions]). A derivative like `.last_maintenance`.
  static const String processedMarkerFile = '.last_deletions';

  MemoryDeletionService(
    this.storage, {
    KBFileParser? parser,
    MemoryRevisionService? revision,
    int maxLedgerEntries = 500,
  }) : parser = parser ?? KBFileParser(),
       revision = revision ?? MemoryRevisionService(storage),
       maxLedgerEntries = maxLedgerEntries {
    _tombstones = MemoryTombstoneStore(
      storage,
      revision: this.revision,
      maxLedgerEntries: maxLedgerEntries,
    );
  }

  late final MemoryTombstoneStore _tombstones;

  /// Deletes a record by id. Returns the ids that were removed.
  Future<MemoryDeleteResult> deleteById(
    String id, {
    bool rebuildGraph = false,
  }) async {
    final type = typeFromId(id);
    if (type == null) return const MemoryDeleteResult([]);
    final content = await storage.readEntity(type, id);
    if (content == null) return const MemoryDeleteResult([]);

    final text = _extractText(type, content);
    await _removeEntity(type, id);
    await _tombstones.recordDeletion(
      id: id,
      type: type,
      fingerprint: memoryTextFingerprint(text ?? id),
      text: text ?? '',
    );
    await _maybeRebuildGraph(rebuildGraph);
    return MemoryDeleteResult([id]);
  }

  /// Deletes every record whose normalized text matches [text] exactly.
  ///
  /// [type] optionally restricts the scan to `question`, `answer` or `note`.
  Future<MemoryDeleteResult> deleteByText(
    String text, {
    String? type,
    bool rebuildGraph = false,
  }) async {
    final normalized = normalizeMemoryText(text);
    if (normalized.isEmpty) return const MemoryDeleteResult([]);

    final types = type != null ? [type.toLowerCase()] : _allTypes;
    final deleted = <String>[];
    for (final t in types) {
      deleted.addAll(await _deleteMatchingInType(normalized, t));
    }

    if (deleted.isNotEmpty) await _maybeRebuildGraph(rebuildGraph);
    return MemoryDeleteResult(deleted);
  }

  Future<List<String>> _deleteMatchingInType(
    String normalized,
    String type,
  ) async {
    final deleted = <String>[];
    for (final id in await storage.listEntityIds(type)) {
      final removedId = await _deleteIfTextMatches(normalized, type, id);
      if (removedId != null) deleted.add(removedId);
    }
    return deleted;
  }

  Future<String?> _deleteIfTextMatches(
    String normalized,
    String type,
    String id,
  ) async {
    final content = await storage.readEntity(type, id);
    if (content == null) return null;
    final entityText = _extractText(type, content);
    if (entityText == null) return null;
    if (normalizeMemoryText(entityText) != normalized) return null;
    await _removeEntity(type, id);
    await _tombstones.recordDeletion(
      id: id,
      type: type,
      fingerprint: memoryTextFingerprint(entityText),
      text: entityText,
    );
    return id;
  }

  /// True when [id] is present among the deleted records: the per-record
  /// `deleted/` directory first, then the legacy ledger (records deleted
  /// before the `deleted/` mechanism existed).
  Future<bool> isDeleted(String id) => _tombstones.hasId(id);

  /// True when text with the same normalized fingerprint was deleted.
  Future<bool> hasDeletedText(String text) async {
    final fingerprint = memoryTextFingerprint(text);
    if (await _tombstones.byFingerprint(fingerprint) != null) return true;
    return _tombstones.all().then(
      (all) => all.any((d) => d.fingerprint == fingerprint),
    );
  }

  /// Deletions a consolidation run has not been warned about yet — the
  /// per-record files in `deleted/` whose fingerprint is not in the local,
  /// gitignored [processedMarkerFile] marker.
  ///
  /// Unlike the legacy [pendingDeletions] cursor (a shared global `seq`
  /// counter), this is a set difference: it survives branching and merging
  /// — deletions that arrive from another branch after the marker was
  /// written are still reported, so cleanup notices can never be lost.
  Future<List<MemoryDeletion>> unprocessedDeletions({int limit = 50}) async {
    final processed = await _parseMarker();
    final pending = (await _tombstones.all())
        .where((d) => !processed.contains(d.fingerprint))
        .toList();
    pending.sort((a, b) => a.id.compareTo(b.id));
    if (pending.length > limit) pending.removeRange(0, pending.length - limit);
    return pending;
  }

  /// Marks [deletions] as processed: adds their fingerprints to the local
  /// [processedMarkerFile] marker, so [unprocessedDeletions] stops
  /// reporting them.
  ///
  /// The marker is a derivative file (kept out of git by
  /// [MemoryRepoInit]), so it is never involved in merges — each clone
  /// tracks its own consolidation progress independently.
  Future<void> markDeletionsProcessed(List<MemoryDeletion> deletions) async {
    if (deletions.isEmpty) return;
    final processed = await _parseMarker();
    processed.addAll(deletions.map((d) => d.fingerprint));
    final lines = processed.toList()..sort();
    await storage.writeFile(processedMarkerFile, '${lines.join('\n')}\n');
  }

  /// Every deletion known to this store — mirror/recovery convergence
  /// input. See [MemoryTombstoneStore.all].
  Future<List<MemoryDeletion>> allDeletions() => _tombstones.all();

  /// Applies a tombstone that arrived from outside this store (a mirror
  /// import, a git-layer recovery, a hosted sync). Idempotent.
  Future<void> applyExternalTombstone({
    required String id,
    required String type,
    required String fingerprint,
    String text = '',
    String deletedAt = '',
    int deletedRev = 0,
  }) => _tombstones.apply(
    id: id,
    type: type,
    fingerprint: fingerprint,
    text: text,
    deletedAt: deletedAt,
    deletedRev: deletedRev,
  );

  /// The exact on-disk name of a deletion record (mirror format).
  static String deletedFileName(String id, String fingerprint) =>
      MemoryTombstoneStore.deletedFileName(id, fingerprint);

  /// Parses a `deleted/<id>_<fingerprint8>.md` record. Public so mirrors
  /// and recovery passes reuse the exact same format.
  static MemoryDeletion? parseDeletedFile(String baseName, String content) =>
      MemoryTombstoneStore.parseDeletedFile(baseName, content);

  /// Ledger entries with [seq] greater than the consolidation cursor.
  ///
  /// Legacy API kept for backward compatibility; new code should use
  /// [unprocessedDeletions], which cannot lose deletions across git
  /// branches (the `seq` cursor is a global counter that does not survive
  /// branching: deletions merged in after the cursor was written are never
  /// reported again).
  Future<List<MemoryDeletion>> pendingDeletions({int limit = 50}) =>
      _tombstones.pendingDeletions(limit: limit);

  /// Advances the consolidation cursor so processed deletions are not fed
  /// to the consolidation agent again (append-only cursor line).
  ///
  /// Legacy API — see [pendingDeletions].
  Future<void> markConsolidated(int seq) => _tombstones.markConsolidated(seq);

  /// Renders cleanup instructions for [deletions] so the consolidation agent
  /// removes statements sourced from deleted records instead of merging them
  /// forward into MEMORY.md. Returns [extraInstructions] unchanged when the
  /// list is empty.
  static String buildCleanupNotices(
    String extraInstructions,
    List<MemoryDeletion> deletions,
  ) {
    if (deletions.isEmpty) return extraInstructions;
    final notices = deletions
        .map((d) => '- ${d.type} ${d.id}: ${d.text.isEmpty ? d.id : d.text}')
        .join('\n');
    final prefix = extraInstructions.isEmpty ? '' : '$extraInstructions\n';
    return '$prefix'
        'The following memory records were deleted by the user since the last '
        'consolidation. Remove any statements derived from them from the '
        'summary instead of preserving them:\n$notices';
  }

  // --- internals -----------------------------------------------------------

  /// Removes the entity: tombstone-in-place on git-backed file storage so
  /// merges never see a file deletion, physical delete everywhere else.
  Future<void> _removeEntity(String type, String id) async {
    final s = storage;
    if (s is KbTombstoneCapable) {
      await (s as KbTombstoneCapable).tombstoneEntity(type, id);
    } else {
      await s.deleteEntity(type, id);
    }
  }

  /// Physically removes tombstoned entity files (git-backed file storage
  /// only; other backends delete eagerly and have nothing to purge).
  ///
  /// Run during maintenance when no concurrent agent is writing memory —
  /// purging re-introduces file deletions into git history, which is safe
  /// only when nothing else touches the same files. The tombstone records
  /// are the durable history, so purge loses nothing.
  Future<List<String>> purgeTombstones() async {
    final s = storage;
    if (s is KbTombstoneCapable) {
      return await (s as KbTombstoneCapable).purgeTombstones();
    }
    return const [];
  }

  static const List<String> _allTypes = ['question', 'answer', 'note'];

  String? _extractText(String type, String content) =>
      parser.entityText(type, content);

  Future<Set<String>> _parseMarker() async =>
      (await storage.readFile(processedMarkerFile) ?? '')
          .split('\n')
          .map((l) => l.trim())
          .where((l) => l.isNotEmpty)
          .toSet();

  Future<void> _maybeRebuildGraph(bool rebuildGraph) async {
    if (!rebuildGraph) return;
    try {
      await KBGraphBuilder(storage).build();
    } catch (_) {
      // Graph rebuild is a consistency nicety; never fail the delete for it.
    }
  }
}
