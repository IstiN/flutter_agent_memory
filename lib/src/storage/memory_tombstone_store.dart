import '../utils/date_utils.dart';
import '../utils/memory_utils.dart';
import 'kb_storage.dart';
import 'memory/memory_revision_service.dart';
import 'memory_clock.dart';

/// A single tombstone entry from the deletion ledger (`DELETIONS.md`).
class MemoryDeletion {
  /// Monotonic sequence number of the deletion (1-based).
  final int seq;

  /// Deleted record id (`q_0001`, `a_0002`, `n_0003`, ...).
  final String id;

  /// Entity type: `question`, `answer` or `note`.
  final String type;

  /// SHA-256 fingerprint of the normalized record text.
  final String fingerprint;

  /// UTC timestamp of the deletion.
  final String deletedAt;

  /// Trimmed single-line excerpt of the deleted text (for consolidation
  /// cleanup notices).
  final String text;

  /// Logical revision of the deletion (Lamport clock tick at delete time):
  /// an add/update with rev <= deletedRev never resurrects the note (AC3).
  /// 0 for legacy tombstones recorded before revisions existed.
  final int deletedRev;

  const MemoryDeletion({
    required this.seq,
    required this.id,
    required this.type,
    required this.fingerprint,
    required this.deletedAt,
    required this.text,
    this.deletedRev = 0,
  });
}

/// The tombstone record store: per-note `deleted/<id>_<fingerprint8>.md`
/// files plus the legacy append-only `DELETIONS.md` ledger.
///
/// Split out of [MemoryDeletionService] (crap4dart class_size gate): this
/// class owns everything about tombstone *records* — reading, writing,
/// parsing (tolerating git union-merge output), the legacy consolidation
/// cursor, and compaction. The deletion *service* keeps the delete
/// workflows and delegates record concerns here.
class MemoryTombstoneStore {
  MemoryTombstoneStore(
    this.storage, {
    MemoryRevisionService? revision,
    MemoryClock? clock,
    this.maxLedgerEntries = 500,
  }) : revision = revision ?? MemoryRevisionService(storage),
       clock = clock ?? MemoryClock(storage);

  static const String ledgerFile = 'DELETIONS.md';
  static const String deletedDir = 'deleted';

  final KbStorage storage;
  final MemoryRevisionService revision;
  final MemoryClock clock;
  final int maxLedgerEntries;

  /// The exact on-disk name of a deletion record (mirror format): a pure
  /// function of `(id, fingerprint)` with the 8-hex fingerprint prefix,
  /// matching the legacy `memory/deleted/n_NNNN_<hash>.md` names 1:1.
  static String deletedFileName(String id, String fingerprint) =>
      '$deletedDir/${id}_${fingerprint.substring(0, 8)}.md';

  /// Parses a `deleted/<id>_<fingerprint8>.md` record. Public so mirrors
  /// and recovery passes reuse the exact same format.
  static MemoryDeletion? parseDeletedFile(String baseName, String content) {
    String? field(String key) {
      final match = RegExp(
        '^$key:[ \\t]*(.*)\$',
        multiLine: true,
      ).firstMatch(content);
      return match?.group(1)?.trim();
    }

    final id = field('id') ?? '';
    if (id.isEmpty) return null;
    var fingerprint = field('fingerprint') ?? '';
    var type = field('type') ?? '';
    if (type.isEmpty) type = typeFromId(id) ?? '';
    if (fingerprint.isEmpty) fingerprint = memoryTextFingerprint(id);
    final deletedRev = int.tryParse(field('deletedRev') ?? '') ?? 0;
    // Body after the frontmatter block is the text excerpt.
    final body = content.split('\n---\n').last.trim();
    return MemoryDeletion(
      seq: 0,
      id: id,
      type: type,
      fingerprint: fingerprint,
      deletedAt: '',
      text: body,
      deletedRev: deletedRev,
    );
  }

  /// Every deletion known to this store: the union of the per-record
  /// `deleted/` files and the legacy ledger, deduplicated by
  /// (id, fingerprint), sorted by id.
  Future<List<MemoryDeletion>> all() async {
    final byKey = <String, MemoryDeletion>{};
    for (final path in await storage.listFilePaths(deletedDir)) {
      final d = parseDeletedFile(
        baseName(path),
        await storage.readFile(path) ?? '',
      );
      if (d != null) byKey['${d.id}|${d.fingerprint}'] = d;
    }
    for (final d in parseLedger(await storage.readFile(ledgerFile))) {
      byKey.putIfAbsent('${d.id}|${d.fingerprint}', () => d);
    }
    final list = byKey.values.toList()..sort((a, b) => a.id.compareTo(b.id));
    return list;
  }

  /// The tombstone whose fingerprint matches, if any.
  Future<MemoryDeletion?> byFingerprint(String fingerprint) async {
    for (final d in await all()) {
      if (d.fingerprint == fingerprint) return d;
    }
    return null;
  }

  /// True when any tombstone exists for [id].
  Future<bool> hasId(String id) async {
    final prefix = '${id}_';
    for (final path in await storage.listFilePaths(deletedDir)) {
      if (baseName(path).startsWith(prefix)) return true;
    }
    return parseLedger(
      await storage.readFile(ledgerFile),
    ).any((d) => d.id == id);
  }

  /// Records a deletion made through this store: appends the ledger entry,
  /// writes the deterministic per-note tombstone file, bumps the revision.
  Future<void> recordDeletion({
    required String id,
    required String type,
    required String fingerprint,
    required String text,
    String? deletedAt,
  }) async {
    final existing = await storage.readFile(ledgerFile);
    final parsed = parseLedgerWithCursor(existing);
    // The deletion is a write: it takes a logical revision so a stale add
    // (rev <= deletedRev) can never resurrect the note (AC3).
    final deletedRev = await clock.tick();
    final entry = MemoryDeletion(
      seq: parsed.nextSeq,
      id: id,
      type: type,
      fingerprint: fingerprint,
      deletedAt: deletedAt ?? currentUtcTimestamp(),
      text: sanitizeLedgerText(text),
      deletedRev: deletedRev,
    );
    if (existing == null) {
      await storage.writeFile(ledgerFile, ledgerHeader(0));
    }
    // Append-only: the previous ledger content is never rewritten, so a
    // delete can never destroy tombstones written by another process,
    // another branch, or an older/foreign format version.
    await storage.appendToFile(ledgerFile, formatEntry(entry));
    // The per-record deletion file is the durable, conflict-free record.
    // Content is deterministic (no wall clock, no volatile fields) so
    // concurrent branches produce byte-identical files for the same
    // deletion.
    await storage.writeFile(
      deletedFileName(entry.id, entry.fingerprint),
      formatDeletedFile(entry),
    );
    await revision.bump();
    await maybeCompact(parsed.entries);
  }

  /// Applies a tombstone that arrived from outside this store (a mirror
  /// import, a git-layer recovery, a hosted sync). Idempotent: an already
  /// known (id, fingerprint) pair is a no-op.
  ///
  /// [deletedAt] may be empty when the original deletion timestamp is
  /// unknown (e.g. recovered from history); the deletion fact itself does
  /// not depend on it.
  Future<void> apply({
    required String id,
    required String type,
    required String fingerprint,
    String text = '',
    String deletedAt = '',
    int deletedRev = 0,
  }) async {
    final existing = await byFingerprint(fingerprint);
    if (existing != null &&
        existing.id == id &&
        existing.deletedRev >= deletedRev) {
      return;
    }
    // Observe the remote revision so this replica's clock keeps pace.
    final rev = await clock.observe(deletedRev);
    final nextSeq = parseLedgerWithCursor(
      await storage.readFile(ledgerFile),
    ).nextSeq;
    final entry = MemoryDeletion(
      seq: nextSeq,
      id: id,
      type: type,
      fingerprint: fingerprint,
      deletedAt: deletedAt,
      text: sanitizeLedgerText(text),
      deletedRev: rev > deletedRev ? rev : deletedRev,
    );
    await storage.writeFile(
      deletedFileName(id, fingerprint),
      formatDeletedFile(entry),
    );
    // Legacy ledger entry so pre-deleted/-era consumers stay correct.
    final ledger = await storage.readFile(ledgerFile);
    if (ledger == null) await storage.writeFile(ledgerFile, ledgerHeader(0));
    await storage.appendToFile(ledgerFile, formatEntry(entry));
    await revision.bump();
  }

  /// Ledger entries with [seq] greater than the consolidation cursor.
  ///
  /// Legacy API: the `seq` cursor is a global counter that does not survive
  /// branching (deletions merged in after the cursor was written are never
  /// reported again) — new code uses the set-difference marker instead.
  Future<List<MemoryDeletion>> pendingDeletions({int limit = 50}) async {
    final parsed = parseLedgerWithCursor(await storage.readFile(ledgerFile));
    final pending = parsed.entries.where((d) => d.seq > parsed.cursor).toList()
      ..sort((a, b) => a.seq.compareTo(b.seq));
    if (pending.length > limit) pending.removeRange(0, pending.length - limit);
    return pending;
  }

  /// Advances the consolidation cursor (append-only `consolidatedUpTo:`
  /// line; the parser takes the max over all of them).
  Future<void> markConsolidated(int seq) async {
    final existing = await storage.readFile(ledgerFile);
    final cursor = parseLedgerWithCursor(existing).cursor;
    if (seq <= cursor) return;
    if (existing == null) {
      await storage.writeFile(ledgerFile, ledgerHeader(seq));
      return;
    }
    await storage.appendToFile(ledgerFile, 'consolidatedUpTo: $seq\n');
  }

  // --- internals -----------------------------------------------------------

  /// Rewrites the ledger only when it grew past twice [maxLedgerEntries] —
  /// the single rare read-modify-write path. Refuses to run on a ledger it
  /// could not parse at all, so unrecognized content is never clobbered.
  Future<void> maybeCompact(List<MemoryDeletion> entries) async {
    if (entries.isEmpty || entries.length < maxLedgerEntries * 2) return;
    final cursor = parseLedgerWithCursor(
      await storage.readFile(ledgerFile),
    ).cursor;
    final kept = entries.sublist(entries.length - maxLedgerEntries);
    final buffer = StringBuffer(ledgerHeader(cursor));
    for (final e in kept) {
      buffer.write(formatEntry(e));
    }
    await storage.writeFile(ledgerFile, buffer.toString());
  }

  static String ledgerHeader(int consolidatedUpTo) =>
      '---\nconsolidatedUpTo: $consolidatedUpTo\n---\n';

  static String formatEntry(MemoryDeletion e) =>
      '- seq: ${e.seq} | id: ${e.id} | type: ${e.type} | '
      'fingerprint: ${e.fingerprint} | deletedAt: ${e.deletedAt} | '
      'rev: ${e.deletedRev} | text: ${e.text}\n';

  /// Deterministic content: identical for the same (id, fingerprint, text)
  /// on every branch and every machine, so git add/add merges of the same
  /// deletion are trivial.
  static String formatDeletedFile(MemoryDeletion e) =>
      '''
---
id: ${e.id}
fingerprint: ${e.fingerprint}
type: ${e.type}
deletedRev: ${e.deletedRev}
---

${e.text}
''';

  static String sanitizeLedgerText(String text) {
    final oneLine = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    final withoutPipes = oneLine.replaceAll('|', '/');
    return withoutPipes.length > 160
        ? '${withoutPipes.substring(0, 157)}...'
        : withoutPipes;
  }

  static String baseName(String path) =>
      path.replaceAll('\\', '/').split('/').last;

  static List<MemoryDeletion> parseLedger(String? content) =>
      parseLedgerWithCursor(content).entries;

  /// Parses the append-only line ledger, tolerating git union-merge output:
  /// duplicate entry lines are collapsed by (seq, id), entries are sorted
  /// by seq, and the consolidation cursor is the max over every
  /// `consolidatedUpTo:` line (a union merge may contain several headers).
  static LedgerParse parseLedgerWithCursor(String? content) {
    if (content == null || content.isEmpty) {
      return (entries: const [], cursor: 0, nextSeq: 1);
    }
    var cursor = 0;
    final entries = <MemoryDeletion>[];
    final seen = <String>{};
    for (final line in content.split('\n')) {
      final trimmed = line.trim();
      final cursorValue = _parseCursorLine(trimmed);
      if (cursorValue != null) {
        if (cursorValue > cursor) cursor = cursorValue;
        continue;
      }
      final entry = _parseEntryLine(trimmed);
      if (entry != null && seen.add('${entry.seq}|${entry.id}')) {
        entries.add(entry);
      }
    }
    entries.sort((a, b) => a.seq.compareTo(b.seq));
    final maxSeq = entries.isEmpty
        ? 0
        : entries.map((e) => e.seq).reduce((a, b) => a > b ? a : b);
    return (entries: entries, cursor: cursor, nextSeq: maxSeq + 1);
  }

  static int? _parseCursorLine(String line) {
    if (!line.startsWith('consolidatedUpTo:')) return null;
    return int.tryParse(line.split(':')[1].trim()) ?? 0;
  }

  static MemoryDeletion? _parseEntryLine(String line) =>
      line.startsWith('- seq:') ? _parseEntry(line) : null;

  static MemoryDeletion? _parseEntry(String line) {
    final fields = _parseLedgerFields(line);
    final seq = int.tryParse(fields['seq'] ?? '');
    final id = fields['id'] ?? '';
    // Tolerate entries written by older/foreign formats: the type can be
    // derived from the id prefix, the fingerprint recomputed from the text.
    var type = fields['type'] ?? '';
    if (type.isEmpty && id.isNotEmpty) type = typeFromId(id) ?? '';
    final text = fields['text'] ?? '';
    var fingerprint = fields['fingerprint'] ?? '';
    if (fingerprint.isEmpty && text.isNotEmpty) {
      fingerprint = memoryTextFingerprint(text);
    }
    if (seq == null || id.isEmpty || type.isEmpty) return null;
    return MemoryDeletion(
      seq: seq,
      id: id,
      type: type,
      fingerprint: fingerprint,
      deletedAt: fields['deletedAt'] ?? '',
      text: text,
      deletedRev: int.tryParse(fields['rev'] ?? '') ?? 0,
    );
  }

  /// Splits a `- key: value | key: value | ...` line into a field map.
  static Map<String, String> _parseLedgerFields(String line) {
    final fields = <String, String>{};
    for (final part in line.substring(2).split('|')) {
      final idx = part.indexOf(':');
      if (idx <= 0) continue;
      fields[part.substring(0, idx).trim()] = part.substring(idx + 1).trim();
    }
    return fields;
  }
}

/// Named result of [MemoryTombstoneStore.parseLedgerWithCursor].
typedef LedgerParse = ({List<MemoryDeletion> entries, int cursor, int nextSeq});

/// Maps a record id prefix to its entity type (`q_` → question, ...).
String? typeFromId(String id) {
  final lower = id.toLowerCase();
  if (lower.startsWith('q_')) return 'question';
  if (lower.startsWith('a_')) return 'answer';
  if (lower.startsWith('n_')) return 'note';
  return null;
}
