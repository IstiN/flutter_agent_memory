/// Search-hit value types (pure Dart, web-safe): shared by the lexical
/// search, the hybrid search and the HTTP client.
library;

import '../storage/kb_memory_record.dart';

/// How a hit matched the query.
enum MemoryMatchKind { exact, token, lemma, alias, bm25, semantic }

/// One ranked search hit — the record id is always present.
class MemorySearchHit {
  final MemoryRecord record;
  final double score;
  final MemoryMatchKind kind;

  const MemorySearchHit({
    required this.record,
    required this.score,
    required this.kind,
  });

  @override
  String toString() =>
      'MemorySearchHit(${record.id}, ${kind.name}, '
      '${score.toStringAsFixed(3)})';
}
