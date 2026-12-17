import 'kb_memory_record.dart';

/// Result of a memory write: what was stored and whether it was new.
///
/// `created=false` means an existing record matched (by id or content
/// fingerprint) — the caller gets the EXISTING record with its stable id,
/// so harness tools can warn about duplicates instead of silently
/// dropping the write (the pre-0.2.6 add* contract returned an unwritten
/// record with a fresh id, indistinguishable from a successful add).
class MemoryWriteResult {
  final MemoryRecord record;

  /// True when the store gained a new record.
  final bool created;

  /// How an existing record matched: `id`, `fingerprint`, `tombstone`,
  /// or null when created.
  final String? matchedBy;

  const MemoryWriteResult({
    required this.record,
    required this.created,
    this.matchedBy,
  });

  @override
  String toString() =>
      'MemoryWriteResult(created: $created, matchedBy: $matchedBy)';
}
