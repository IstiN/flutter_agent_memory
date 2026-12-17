part of 'kb_memory_store.dart';

/// GOAL #2607 owner-feedback contract (issue #6), 0.2.6: upsert write
/// results, preview (dry-run), duplicate lookup, merge and first-class
/// sensitivity marking. Lives in a part file to keep the store class
/// itself within the crap4dart size gates; same library, so private
/// members stay accessible.
extension MemoryUxWrites on KBMemoryStore {
  // --- 0.2.6 write contract: upsert / preview / merge / sensitivity --------

  /// First-class sensitivity marking: writes the `sensitive: true`
  /// frontmatter flag (kept through the same write-through journal path).
  Future<void> _markSensitive(String type, String id) =>
      _applySensitiveFlag(type, id, true);

  Future<void> _applySensitiveFlag(
    String type,
    String id,
    bool sensitive,
  ) async {
    final content = await storage.readEntity(type, id);
    if (content == null) return;
    final marked = withSensitiveFlag(content, sensitive);
    if (marked == content) return;
    final rev = await _clock.tick();
    final finalContent = MemoryClock.withRev(marked, rev);
    await storage.writeEntity(type, id, finalContent);
    await _journal.appendStoreWrite(
      op: 'upsert',
      type: type,
      id: id,
      content: finalContent,
      rev: rev,
    );
  }

  /// Exact-duplicate lookup by normalized content fingerprint — the
  /// record a `remember*` call would return as `created=false`.
  Future<MemoryRecord?> findDuplicate(String text) async {
    final fp = memoryTextFingerprint(text);
    final all = await list();
    for (final record in all) {
      if (memoryTextFingerprint(record.text) == fp) return record;
    }
    return null;
  }

  /// Upsert a note: identical normalized text returns the EXISTING record
  /// (`created=false`) with its stable id instead of silently dropping
  /// the write.
  Future<MemoryWriteResult> rememberNote(
    String text, {
    String author = 'agent',
    String? area,
    List<String>? topics,
    List<String>? tags,
    double importance = 0.5,
    bool sensitive = false,
  }) => _remember(
    text,
    (t) => addNote(
      text: t,
      author: author,
      area: area,
      topics: topics,
      tags: tags,
      importance: importance,
      sensitive: sensitive,
    ),
    'note',
  );

  Future<MemoryWriteResult> rememberAnswer(
    String text, {
    String author = 'agent',
    String? area,
    List<String>? topics,
    List<String>? tags,
    String? answersQuestion,
    double importance = 0.5,
    bool sensitive = false,
  }) => _remember(
    text,
    (t) => addAnswer(
      text: t,
      author: author,
      area: area,
      topics: topics,
      tags: tags,
      answersQuestion: answersQuestion,
      importance: importance,
      sensitive: sensitive,
    ),
    'answer',
  );

  Future<MemoryWriteResult> rememberQuestion(
    String text, {
    String author = 'agent',
    String? area,
    List<String>? topics,
    List<String>? tags,
    String? answeredBy,
    double importance = 0.5,
    bool sensitive = false,
  }) => _remember(
    text,
    (t) => addQuestion(
      text: t,
      author: author,
      area: area,
      topics: topics,
      tags: tags,
      answeredBy: answeredBy,
      importance: importance,
      sensitive: sensitive,
    ),
    'question',
  );

  Future<MemoryWriteResult> _remember(
    String text,
    Future<MemoryRecord> Function(String) add,
    String type,
  ) async {
    final existing = await findDuplicate(text);
    if (existing != null) {
      return MemoryWriteResult(
        record: existing,
        created: false,
        matchedBy: 'fingerprint',
      );
    }
    final record = await add(text);
    final stored = await storage.readEntity(type, record.id) != null;
    return MemoryWriteResult(
      record: record,
      created: stored,
      matchedBy: stored ? null : 'tombstone',
    );
  }

  /// Preview: what [rememberNote] would store, WITHOUT writing anything
  /// (enrichment still runs so the preview shows the real result).
  Future<MemoryWriteResult> previewNote(
    String text, {
    String author = 'agent',
    String? area,
    List<String>? topics,
    List<String>? tags,
    double importance = 0.5,
    bool sensitive = false,
  }) async {
    final existing = await findDuplicate(text);
    if (existing != null) {
      return MemoryWriteResult(
        record: existing,
        created: false,
        matchedBy: 'fingerprint',
      );
    }
    final draft = await addNote(
      text: text,
      author: author,
      area: area,
      topics: topics,
      tags: tags,
      importance: importance,
      sensitive: sensitive,
      dryRun: true,
    );
    return MemoryWriteResult(record: draft, created: true);
  }

  /// Merges records into [keepId]: tags (and relations for notes) are
  /// unioned, dropped ids are tombstoned through the ordinary deletion
  /// flow (recoverable), and the merged record is returned.
  Future<MemoryRecord> mergeRecords(
    String keepId,
    List<String> dropIds, {
    bool mergeTags = true,
    bool mergeRelations = true,
    bool appendText = false,
  }) async {
    final keep = await findById(keepId);
    if (keep == null) throw ArgumentError('Record not found: $keepId');
    final drops = <MemoryRecord>[];
    for (final id in dropIds.toSet()) {
      if (id == keepId) continue;
      final record = await findById(id);
      if (record == null) continue;
      if (record.entityType != keep.entityType) {
        throw ArgumentError(
          'Cannot merge ${record.entityType} into ${keep.entityType}: $id',
        );
      }
      drops.add(record);
    }
    if (drops.isEmpty) return keep;

    final tags = {...keep.tags};
    if (mergeTags) {
      for (final d in drops) {
        tags.addAll(d.tags);
      }
    }
    var relations = keep.note?.relations ?? const <Relation>[];
    if (mergeRelations && keep.entityType == 'note') {
      final seen = {for (final r in relations) '${r.target}|${r.type}'};
      final merged = [...relations];
      for (final d in drops) {
        for (final r in d.note?.relations ?? const <Relation>[]) {
          if (seen.add('${r.target}|${r.type}')) merged.add(r);
        }
      }
      relations = merged;
    }
    var text = keep.text;
    if (appendText) {
      for (final d in drops) {
        if (!text.contains(d.text)) text = '$text\n${d.text}';
      }
    }

    await updateRecord(
      keepId,
      text: text == keep.text ? null : text,
      tags: tags.toList(),
      relations: keep.entityType == 'note' ? relations : null,
      sensitive: keep.sensitive,
    );
    for (final d in drops) {
      await deleteRecord(d.id);
    }
    return (await findById(keepId))!;
  }
}

/// The write pipeline: logical-clock stamping + write-through journal
/// appends. Same library, so private members stay accessible.
extension MemoryWritePipeline on KBMemoryStore {
  /// Persists an entity and write-through-enqueues the sync op (E1): the
  /// journal append happens immediately after the store write, so a crash
  /// between them is impossible and the offline queue never misses a write.
  Future<void> _writeSynced(String type, String id, String content) async {
    final rev = await _clock.tick();
    await storage.writeEntity(type, id, MemoryClock.withRev(content, rev));
    await _journal.appendStoreWrite(
      op: 'upsert',
      type: type,
      id: id,
      content: MemoryClock.withRev(content, rev),
      rev: rev,
    );
  }

  Future<void> _writeQuestion(Question q) =>
      _writeSynced('question', q.id, _renderer.renderQuestion(q, source));

  Future<void> _writeAnswer(Answer a) =>
      _writeSynced('answer', a.id, _renderer.renderAnswer(a, source));

  Future<void> _writeNote(Note n) =>
      _writeSynced('note', n.id, _renderer.renderNote(n, source));

  /// The store's logical clock (Lamport): every write stamps `rev: N`.
  MemoryClock get clock => _clock;
}
