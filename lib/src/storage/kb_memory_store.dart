import '../agents/kb_consolidation_agent.dart';
import '../agents/kb_secret_redaction_agent.dart';
import '../llm/llm_provider.dart';
import '../models/answer.dart';
import '../models/consolidation_result.dart';
import '../models/memory_level.dart';
import '../models/memory_type.dart';
import '../models/note.dart';
import '../models/question.dart';
import '../models/relation.dart';
import '../utils/date_utils.dart';
import '../utils/memory_utils.dart';
import 'file_kb_storage_factory.dart'
    if (dart.library.html) 'file_kb_storage_factory_stub.dart';

export '../utils/memory_utils.dart';

export 'memory/memory_consolidation_writer.dart';
export 'memory/memory_dedup_service.dart';
export 'memory/memory_level_service.dart';
export 'memory/memory_provenance_service.dart';
export 'memory/memory_revision_service.dart';
export 'memory_deletion_service.dart';
export 'kb_memory_enrichment.dart';
export 'kb_memory_record.dart';

import 'kb_file_parser.dart';
import 'kb_graph_builder.dart';
import 'kb_id_scheme.dart';
import 'kb_markdown_renderer.dart';
import 'kb_memory_enrichment.dart';
import 'kb_memory_record.dart';
import 'kb_storage.dart';
import 'memory/memory_consolidation_writer.dart';
import 'memory/memory_dedup_service.dart';
import 'memory/memory_level_service.dart';
import 'memory/memory_provenance_service.dart';
import 'memory/memory_revision_service.dart';
import 'memory_clock.dart';
import 'memory_deletion_service.dart';
import 'memory_sync.dart';
import 'memory_write_result.dart';
import '../overview/memory_overview.dart';

part 'kb_memory_store_helpers.dart';
part 'kb_memory_store_ux.dart';

/// Agent memory store backed by a pluggable [KbStorage] backend.
///
/// Provides CRUD operations for questions, answers, and notes, plus access
/// tracking (last used, access count) that feeds into search ranking.
///
/// The default constructor accepts any [KbStorage] implementation. Use
/// [KBMemoryStore.file] for the classic Markdown file backend.
class KBMemoryStore {
  final KbStorage storage;
  final LlmProvider? provider;
  final String source;

  /// If true, capture methods skip notes/answers/questions whose normalized
  /// text already exists in storage. Defaults to true.
  final bool deduplicateOnCapture;

  /// Optional configuration for automatic memory-level promotion.
  final MemoryPromotionPolicy promotionPolicy;

  /// If true, capture methods skip texts whose fingerprint is in the deletion
  /// ledger (`DELETIONS.md`) — deleted garbage stays deleted even when another
  /// process re-captures the same text from a transcript. Defaults to true.
  final bool respectTombstones;

  final KBFileParser _parser;
  final KbMarkdownRenderer _renderer;
  late final MemoryDedupService _dedup;
  late final MemoryRevisionService _revision;
  late final MemoryLevelService _levels;
  late final MemoryConsolidationWriter _consolidationWriter;
  late final MemoryDeletionService _deletions;
  late final MemoryClock _clock;
  late final MemoryOpJournal _journal;
  late final KBMemoryEnrichment _enrichment;

  KBMemoryStore(
    this.storage, {
    this.provider,
    this.source = 'agent',
    this.deduplicateOnCapture = true,
    this.respectTombstones = true,
    this.promotionPolicy = const MemoryPromotionPolicy(),
  }) : _parser = KBFileParser(),
       _renderer = const KbMarkdownRenderer() {
    _dedup = MemoryDedupService(storage, _parser);
    _revision = MemoryRevisionService(storage);
    _deletions = MemoryDeletionService(
      storage,
      parser: _parser,
      revision: _revision,
    );
    _clock = MemoryClock(storage);
    _journal = MemoryOpJournal(storage);
    _consolidationWriter = MemoryConsolidationWriter(storage, _revision);
    _enrichment = KBMemoryEnrichment(provider);
    _levels = MemoryLevelService(
      storage: storage,
      policy: promotionPolicy,
      deleteRecord: (id) => _deletions.deleteById(id, rebuildGraph: false),
      writeNote: _writeNote,
      listNotes: () async {
        final records = await list(type: 'note', limit: null);
        return records.map((r) => r.note).whereType<Note>().toList();
      },
    );
  }

  /// Creates a store backed by the file-system Markdown directory layout.
  factory KBMemoryStore.file(
    dynamic kbDir, {
    LlmProvider? provider,
    String source = 'agent',
    bool deduplicateOnCapture = true,
    MemoryPromotionPolicy promotionPolicy = const MemoryPromotionPolicy(),
  }) {
    return KBMemoryStore(
      createFileKbStorage(kbDir),
      provider: provider,
      source: source,
      deduplicateOnCapture: deduplicateOnCapture,
      promotionPolicy: promotionPolicy,
    );
  }

  /// Adds a new question to the memory store.
  Future<MemoryRecord> addQuestion({
    required String text,
    String author = 'agent',
    String? area,
    List<String>? topics,
    List<String>? tags,
    String? answeredBy,
    double importance = 0.5,
    bool sensitive = false,
    bool dryRun = false,
  }) async {
    final context = await storage.loadContext();
    final prepared = await _prepareAdd(
      text,
      area: area,
      topics: topics,
      tags: tags,
      prefix: 'q',
      nextId: context.nextQuestionId(),
    );

    final question = Question(
      id: prepared.id,
      author: author,
      text: prepared.text,
      date: prepared.now,
      area: prepared.enriched.area,
      topics: prepared.enriched.topics,
      tags: prepared.enriched.tags,
      answeredBy: answeredBy,
      links: const [],
      importance: importance,
    );

    if (deduplicateOnCapture &&
        await _dedup.hasDuplicateQuestion(question.text)) {
      return _toRecord(question: question);
    }
    if (respectTombstones && await _deletions.hasDeletedText(question.text)) {
      return _toRecord(question: question);
    }

    await _writeQuestion(question);
    return _toRecord(question: question);
  }

  /// Adds a new answer to the memory store.
  Future<MemoryRecord> addAnswer({
    required String text,
    String author = 'agent',
    String? area,
    List<String>? topics,
    List<String>? tags,
    String? answersQuestion,
    double quality = 0.8,
    double importance = 0.5,
    bool sensitive = false,
    bool dryRun = false,
  }) async {
    final context = await storage.loadContext();
    final prepared = await _prepareAdd(
      text,
      area: area,
      topics: topics,
      tags: tags,
      prefix: 'a',
      nextId: context.nextAnswerId(),
      idDiscriminator: answersQuestion,
    );

    final answer = Answer(
      id: prepared.id,
      author: author,
      text: prepared.text,
      date: prepared.now,
      area: prepared.enriched.area,
      topics: prepared.enriched.topics,
      tags: prepared.enriched.tags,
      answersQuestion: answersQuestion,
      quality: quality,
      links: const [],
      importance: importance,
    );

    if (deduplicateOnCapture && await _dedup.hasDuplicateAnswer(answer.text)) {
      return _toRecord(answer: answer, sensitive: sensitive);
    }
    if (respectTombstones && await _deletions.hasDeletedText(answer.text)) {
      return _toRecord(answer: answer, sensitive: sensitive);
    }

    if (!dryRun) {
      await _writeAnswer(answer);
      if (sensitive) await _markSensitive('answer', answer.id);
    }
    return _toRecord(answer: answer, sensitive: sensitive);
  }

  /// Adds a new note to the memory store.
  Future<MemoryRecord> addNote({
    required String text,
    String author = 'agent',
    String? area,
    List<String>? topics,
    List<String>? tags,
    List<String>? answersQuestions,
    double importance = 0.5,
    String? memoryType,
    String? validFrom,
    String? validUntil,
    int? level,
    List<Relation>? relations,
    bool sensitive = false,
    bool dryRun = false,
  }) async {
    final context = await storage.loadContext();
    final prepared = await _prepareAdd(
      text,
      area: area,
      topics: topics,
      tags: tags,
      prefix: 'n',
      nextId: context.nextNoteId(),
    );

    final note = Note(
      id: prepared.id,
      text: prepared.text,
      area: prepared.enriched.area,
      topics: prepared.enriched.topics,
      tags: prepared.enriched.tags,
      author: author,
      date: prepared.now,
      answersQuestions: answersQuestions ?? const [],
      links: const [],
      importance: importance,
      memoryType: MemoryType.normalize(memoryType),
      validFrom: validFrom,
      validUntil: validUntil,
      level: MemoryLevel.normalize(level),
      relations: relations ?? const [],
    );

    if (deduplicateOnCapture && await _dedup.hasDuplicateNote(note)) {
      return _toRecord(note: note, sensitive: sensitive);
    }
    if (respectTombstones && await _deletions.hasDeletedText(note.text)) {
      return _toRecord(note: note, sensitive: sensitive);
    }

    if (!dryRun) {
      await _writeNote(note);
      if (sensitive) await _markSensitive('note', note.id);
    }
    return _toRecord(note: note, sensitive: sensitive);
  }

  /// Deletes a record by id.
  ///
  /// Safe by design: the entity file is removed atomically, a tombstone entry
  /// is appended to `DELETIONS.md`, and the MEMORY.md revision generation is
  /// bumped so an in-flight consolidation cannot write the deleted record back
  /// into the summary. Returns true when a record was actually removed —
  /// repeated calls are idempotent.
  ///
  /// With [rebuildGraph] (default true) GRAPH.md is regenerated afterwards so
  /// it no longer references the deleted node.
  Future<bool> deleteRecord(String id, {bool rebuildGraph = true}) async {
    final result = await _deletions.deleteById(id, rebuildGraph: rebuildGraph);
    if (result.deleted) {
      await _journal.appendStoreWrite(
        op: 'delete',
        type: typeFromId(id) ?? 'note',
        id: id,
      );
    }
    return result.deleted;
  }

  /// Deletes every record whose normalized text matches [text] exactly.
  ///
  /// [type] optionally restricts deletion to `question`, `answer` or `note`;
  /// by default all record types are scanned. Tombstone and revision semantics
  /// match [deleteRecord]. Returns the ids that were removed (empty when
  /// nothing matched).
  Future<MemoryDeleteResult> deleteRecordByText(
    String text, {
    String? type,
    bool rebuildGraph = true,
  }) {
    return _deletions.deleteByText(
      text,
      type: type,
      rebuildGraph: rebuildGraph,
    );
  }

  /// True when [id] was deleted through [deleteRecord]/[deleteRecordByText].
  Future<bool> isDeleted(String id) => _deletions.isDeleted(id);

  /// Physically removes tombstoned entity files (git-backed file storage
  /// only; other backends have nothing to purge).
  ///
  /// Deletions rewrite entity files as tombstones instead of unlinking
  /// them, so git merges/rebases never hit delete/modify conflicts.
  /// Tombstone files accumulate until this runs. Call it only during
  /// maintenance, when no concurrent agent is writing memory — purging
  /// re-introduces file deletions into git history. The `DELETIONS.md`
  /// ledger preserves what was deleted.
  Future<List<String>> purgeTombstones() => _deletions.purgeTombstones();

  /// True when text with the same normalized content was deleted before.
  Future<bool> hasDeletedText(String text) => _deletions.hasDeletedText(text);

  /// Updates the text and/or tags of an existing record.
  Future<MemoryRecord> updateRecord(
    String id, {
    String? text,
    List<String>? tags,
    double? importance,
    String? memoryType,
    String? validFrom,
    String? validUntil,
    int? level,
    List<Relation>? relations,
    bool? sensitive,
  }) async {
    final record = await findById(id);
    if (record == null) throw ArgumentError('Record not found: $id');

    final updated = await (switch (record.entityType) {
      'question' => _updateQuestion(
        record.question!,
        text: text,
        tags: tags,
        importance: importance,
      ),
      'answer' => _updateAnswer(
        record.answer!,
        text: text,
        tags: tags,
        importance: importance,
      ),
      'note' => _updateNote(
        record.note!,
        text: text,
        tags: tags,
        importance: importance,
        memoryType: memoryType,
        validFrom: validFrom,
        validUntil: validUntil,
        level: level,
        relations: relations,
      ),
      _ => throw UnsupportedError(
        'Unsupported entity type: ${record.entityType}',
      ),
    });
    // The flag lives in raw frontmatter, and re-rendering the entity from
    // the model drops unknown lines — re-apply it after every update
    // (no-op when the content already matches). An explicit [sensitive]
    // wins; otherwise the record's current marking is preserved.
    final want = sensitive ?? record.sensitive;
    await _applySensitiveFlag(record.entityType, id, want);
    final fresh = await findById(id);
    return fresh ?? updated;
  }

  Future<MemoryRecord> _updateQuestion(
    Question q, {
    String? text,
    List<String>? tags,
    double? importance,
  }) async {
    final updated = await _updateEntity(
      text ?? q.text,
      q.area,
      q.topics,
      tags ?? q.tags,
      '#question',
      importance ?? q.importance,
    );
    final next = q.copyWith(
      text: updated.text,
      tags: updated.tags,
      topics: updated.topics,
      area: updated.area,
      importance: updated.importance,
    );
    await _writeQuestion(next);
    return _toRecord(question: next);
  }

  Future<MemoryRecord> _updateAnswer(
    Answer a, {
    String? text,
    List<String>? tags,
    double? importance,
  }) async {
    final updated = await _updateEntity(
      text ?? a.text,
      a.area,
      a.topics,
      tags ?? a.tags,
      '#answer',
      importance ?? a.importance,
    );
    final next = a.copyWith(
      text: updated.text,
      tags: updated.tags,
      topics: updated.topics,
      area: updated.area,
      importance: updated.importance,
    );
    await _writeAnswer(next);
    return _toRecord(answer: next);
  }

  Future<MemoryRecord> _updateNote(
    Note n, {
    String? text,
    List<String>? tags,
    double? importance,
    String? memoryType,
    String? validFrom,
    String? validUntil,
    int? level,
    List<Relation>? relations,
  }) async {
    final updated = await _updateEntity(
      text ?? n.text,
      n.area,
      n.topics,
      tags ?? n.tags,
      '#note',
      importance ?? n.importance,
    );
    final next = n.copyWith(
      text: updated.text,
      tags: updated.tags,
      topics: updated.topics,
      area: updated.area,
      importance: updated.importance,
      memoryType: memoryType != null
          ? MemoryType.normalize(memoryType)
          : n.memoryType,
      validFrom: validFrom ?? n.validFrom,
      validUntil: validUntil ?? n.validUntil,
      level: level != null ? MemoryLevel.normalize(level) : n.level,
      relations: relations ?? n.relations,
    );
    await _writeNote(next);
    return _toRecord(note: next);
  }

  Future<_MergedUpdate> _updateEntity(
    String originalText,
    String area,
    List<String> topics,
    List<String> tags,
    String entityTag,
    double importance,
  ) async {
    final updatedText = KBSecretRedactionAgent.redact(originalText);
    final mergedTags = _renderer.buildEntityTags(tags, source, entityTag);
    final enriched = await _enrichment.enrich(
      updatedText,
      area: area.isNotEmpty ? area : null,
      topics: topics,
      tags: mergedTags,
    );
    return (
      text: updatedText,
      tags: enriched.tags,
      topics: enriched.topics,
      area: enriched.area,
      importance: importance,
    );
  }

  /// Records that a record was accessed, incrementing its counter.
  Future<void> recordAccess(String id) async {
    final record = await findById(id);
    if (record == null) return;

    final now = currentUtcTimestamp();
    switch (record.entityType) {
      case 'question':
        final updated = record.question!.copyWith(
          accessCount: record.question!.accessCount + 1,
          lastAccessedAt: now,
        );
        await _writeQuestion(updated);
      case 'answer':
        final updated = record.answer!.copyWith(
          accessCount: record.answer!.accessCount + 1,
          lastAccessedAt: now,
        );
        await _writeAnswer(updated);
      case 'note':
        final updated = record.note!.copyWith(
          accessCount: record.note!.accessCount + 1,
          lastAccessedAt: now,
        );
        await _writeNote(updated);
    }
  }

  /// Finds a single record by id.
  Future<MemoryRecord?> findById(String id) async {
    final type = _typeFromId(id);
    if (type == null) return null;
    final content = await storage.readEntity(type, id);
    if (content == null) return null;
    try {
      return _parseContent(type, content);
    } catch (_) {
      return null;
    }
  }

  /// Lists records, optionally filtered and sorted.
  ///
  /// [asOf] returns only records whose [date] is on or before the given time,
  /// useful for answering "what did I know at date X?".
  Future<List<MemoryRecord>> list({
    String? type,
    List<String>? tags,
    String sortBy = 'lastAccessed',
    int? limit,
    DateTime? asOf,
    bool? sensitive,
  }) async {
    final records = <MemoryRecord>[];
    final types = type != null
        ? [type.toLowerCase()]
        : ['question', 'answer', 'note'];

    for (final t in types) {
      for (final id in await storage.listEntityIds(t)) {
        final record = await _loadRecord(t, id, tags: tags, asOf: asOf);
        if (record == null) continue;
        if (sensitive != null && record.sensitive != sensitive) continue;
        records.add(record);
      }
    }

    _sortRecords(records, sortBy);
    return _limitRecords(records, limit);
  }

  Future<MemoryRecord?> _loadRecord(
    String type,
    String id, {
    List<String>? tags,
    DateTime? asOf,
  }) async {
    try {
      final content = await storage.readEntity(type, id);
      if (content == null) return null;
      final record = _parseContent(type, content);
      if (!_matchesTags(record.tags, tags)) return null;
      if (asOf != null && !_isRecordActiveAt(record, asOf)) return null;
      return record;
    } catch (_) {
      return null;
    }
  }

  bool _matchesTags(List<String> recordTags, List<String>? requested) {
    if (requested == null || requested.isEmpty) return true;
    final normalizedRecordTags = recordTags.map((x) => x.toLowerCase()).toSet();
    final normalizedRequested = requested.map((x) => x.toLowerCase()).toSet();
    return normalizedRequested.any(normalizedRecordTags.contains);
  }

  void _sortRecords(List<MemoryRecord> records, String sortBy) {
    switch (sortBy) {
      case 'accessCount':
        records.sort((a, b) => b.accessCount.compareTo(a.accessCount));
      case 'importance':
        records.sort((a, b) => b.importance.compareTo(a.importance));
      case 'lastAccessed':
      default:
        records.sort((a, b) {
          final aDate = a.lastAccessedAt ?? a.date;
          final bDate = b.lastAccessedAt ?? b.date;
          return bDate.compareTo(aDate);
        });
    }
  }

  List<MemoryRecord> _limitRecords(List<MemoryRecord> records, int? limit) {
    if (limit != null && records.length > limit) {
      return records.sublist(0, limit);
    }
    return records;
  }

  Future<_PreparedAdd> _prepareAdd(
    String text, {
    String? area,
    List<String>? topics,
    List<String>? tags,
    required String prefix,
    required int nextId,
    String? idDiscriminator,
  }) async {
    final safeText = KBSecretRedactionAgent.redact(text);
    final enriched = await _enrichment.enrich(
      safeText,
      area: area,
      topics: topics ?? const [],
      tags: tags ?? const [],
    );
    final id = MemoryIdScheme.allocate(
      prefix,
      nextId,
      safeText,
      answersQuestion: idDiscriminator,
    );
    final now = currentUtcTimestamp();
    return (id: id, text: safeText, now: now, enriched: enriched);
  }

  MemoryRecord _parseContent(String type, String content) {
    switch (type) {
      case 'question':
        final q = _parser.parseQuestion(content);
        return _toRecord(question: q, sensitive: isSensitiveContent(content));
      case 'answer':
        final a = _parser.parseAnswer(content);
        return _toRecord(answer: a, sensitive: isSensitiveContent(content));
      case 'note':
        final n = _parser.parseNote(content);
        return _toRecord(note: n, sensitive: isSensitiveContent(content));
      default:
        throw FormatException('Unknown record type: $type');
    }
  }

  MemoryRecord _toRecord({
    Question? question,
    Answer? answer,
    Note? note,
    bool sensitive = false,
  }) {
    if (question != null) {
      return MemoryRecord(
        entityType: 'question',
        path: storage.describeLocation('question', question.id),
        question: question,
        accessCount: question.accessCount,
        lastAccessedAt: question.lastAccessedAt,
        importance: question.importance,
        sensitive: sensitive,
      );
    }
    if (answer != null) {
      return MemoryRecord(
        entityType: 'answer',
        path: storage.describeLocation('answer', answer.id),
        answer: answer,
        accessCount: answer.accessCount,
        lastAccessedAt: answer.lastAccessedAt,
        importance: answer.importance,
        sensitive: sensitive,
      );
    }
    if (note != null) {
      return MemoryRecord(
        entityType: 'note',
        path: storage.describeLocation('note', note.id),
        note: note,
        accessCount: note.accessCount,
        lastAccessedAt: note.lastAccessedAt,
        importance: note.importance,
        sensitive: sensitive,
      );
    }
    throw ArgumentError('At least one entity must be provided');
  }

  String? _typeFromId(String id) => typeFromId(id);

  /// Adds a typed relation from [sourceId] to [targetId].
  ///
  /// Currently supports notes as the source entity.
  Future<MemoryRecord> addRelation(
    String sourceId,
    String targetId,
    String type, {
    double weight = 1.0,
  }) async {
    final record = await findById(sourceId);
    if (record == null)
      throw ArgumentError('Source record not found: $sourceId');
    if (record.note == null)
      throw ArgumentError(
        'Relations are currently supported only for notes: $sourceId',
      );

    final normalizedType = RelationType.normalize(type);
    final existing = record.note!.relations.where(
      (r) => r.target == targetId && r.type == normalizedType,
    );
    if (existing.isNotEmpty) return record;

    final updated = record.note!.copyWith(
      relations: [
        ...record.note!.relations,
        Relation(
          source: sourceId,
          target: targetId,
          type: normalizedType,
          weight: weight,
        ),
      ],
    );
    await _writeNote(updated);
    return _toRecord(note: updated);
  }

  /// Promotes a note to a higher memory level (1 raw → 2 consolidated → 3 concept).
  Future<MemoryRecord> promote(String id, int targetLevel) async {
    final record = await findById(id);
    if (record == null) throw ArgumentError('Record not found: $id');
    if (record.note == null)
      throw ArgumentError(
        'Promotion is currently supported only for notes: $id',
      );

    final newLevel = MemoryLevel.normalize(targetLevel);
    if (newLevel <= record.note!.level) {
      throw ArgumentError(
        'Target level $targetLevel is not higher than current level ${record.note!.level}',
      );
    }

    final updated = record.note!.copyWith(level: newLevel);
    await _writeNote(updated);
    return _toRecord(note: updated);
  }

  /// Regenerates `GRAPH.md` from the current knowledge base.
  Future<void> buildGraph() async {
    await KBGraphBuilder(storage).build();
  }

  /// Builds a serializable overview of the memory store: record list plus a
  /// typed graph (nodes = records, edges = relations/answers/wiki-links).
  ///
  /// Pure data, no LLM calls — safe for UI snapshots in a Flutter app. See
  /// [MemoryOverviewService] for the filter parameters.
  Future<MemoryOverview> overview({
    List<String>? types,
    String? area,
    String? author,
    List<String>? tags,
    int? limit,
  }) {
    return MemoryOverviewService(
      storage,
      parser: _parser,
    ).build(types: types, area: area, author: author, tags: tags, limit: limit);
  }

  /// Reads the current [MEMORY.md] file and returns its revision hash along
  /// with the content.
  Future<MemoryRevision> readMemoryRevision() => _revision.read();

  /// Writes [content] to [MEMORY.md] only if the current revision matches
  /// [expectedHash]. Returns true when the write succeeded, false if the file
  /// was modified concurrently.
  Future<bool> writeMemoryRevision(String content, String expectedHash) =>
      _revision.write(content, expectedHash);

  /// Consolidates the top [limit] memory records into a high-level summary and
  /// reusable skill cards using an LLM.
  ///
  /// If [expectedRevisionHash] is provided, the write is conditional on the
  /// existing MEMORY.md still matching that hash — any [deleteRecord] that
  /// happened in the meantime bumps the revision, so a stale consolidation
  /// fails instead of resurrecting deleted records.
  ///
  /// Records deleted since the previous consolidation are passed to the agent
  /// as cleanup instructions, so statements sourced from them are removed from
  /// MEMORY.md rather than merged forward.
  Future<ConsolidationResult> consolidate({
    String extraInstructions = '',
    int limit = 100,
    String? expectedRevisionHash,
  }) async {
    if (provider == null) {
      throw StateError('An LLM provider is required for consolidation.');
    }

    final agent = KBConsolidationAgent(provider!);
    final records = await list(limit: limit);
    final existingSummary = await _readExistingSummary(this);
    final pendingDeletions = await _deletions.unprocessedDeletions();
    final instructions = MemoryDeletionService.buildCleanupNotices(
      extraInstructions,
      pendingDeletions,
    );

    final result = await agent.consolidate(
      records,
      existingSummary: existingSummary,
      extraInstructions: instructions,
    );

    await _consolidationWriter.write(
      result,
      expectedRevisionHash: expectedRevisionHash,
    );
    if (pendingDeletions.isNotEmpty) {
      // Set-difference marker, local to this clone: deletions that merge
      // in from other branches later are still reported on the next run.
      await _deletions.markDeletionsProcessed(pendingDeletions);
    }
    return result;
  }

  /// Promotes or expires notes according to [promotionPolicy] and returns the
  /// number of records changed.
  ///
  /// Should be called periodically (e.g. from a background job) rather than
  /// on every write.
  Future<int> maintainMemoryLevels() => _levels.maintain();

  /// Copies a note into another [targetStore] with a provenance marker.
  ///
  /// The copied note receives a `(said in <sourceScope>)` suffix so the
  /// receiving scope can evaluate the source of the fact. Returns the created
  /// record, or null if the note could not be copied (e.g. duplicate).
  Future<MemoryRecord?> copyNoteToScope(
    String noteId,
    KBMemoryStore targetStore, {
    required String sourceScope,
  }) async {
    final record = await findById(noteId);
    if (record == null || record.note == null) return null;

    final note = record.note!;
    final copy = await MemoryProvenanceService.prepareCopy(note, sourceScope, (
      normalized,
    ) async {
      final existing = await targetStore.list(type: 'note', limit: null);
      return existing.any((r) {
        final n = r.note;
        return n != null && normalizeMemoryText(n.text) == normalized;
      });
    });
    if (copy == null) return null;

    return targetStore.addNote(
      text: copy.text,
      author: note.author,
      area: note.area,
      topics: List.of(note.topics),
      tags: List.of(note.tags),
      importance: note.importance,
      memoryType: note.memoryType,
      level: MemoryLevel.raw,
    );
  }
}
