/// BM25 memory search with local normalization and an alias hook
/// (issue #7, 0.3.0). Additive: `KBSearchEngine` is untouched; this is
/// the new preferred entry (`store.search(...)`).
///
/// Pipeline: exact normalized match → token match (raw or stemmed) →
/// alias-expanded match → BM25 ranking with boosts (importance, level,
/// recency). No network, no LLM: a fake provider that throws if called is
/// the AC5 guard.
library;

import 'dart:math' as math;

import '../storage/kb_memory_store.dart';
import 'memory_aliases.dart';
import 'memory_text_normalizer.dart';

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

/// BM25 searcher over a [KBMemoryStore]'s records.
class MemorySearch {
  MemorySearch(this.store, {this.aliases = const MemoryAliases()});

  final KBMemoryStore store;
  final MemoryAliases aliases;

  /// BM25 parameters (standard defaults).
  static const double k1 = 1.2;
  static const double b = 0.75;

  Future<List<MemorySearchHit>> search(
    String query, {
    int limit = 20,
    String? type,
    List<String>? tags,
    bool includeSensitive = true,
  }) async {
    final normalizedQuery = normalizeMemoryText(query);
    if (normalizedQuery.isEmpty) return const [];

    final rawQueryTokens = normalizeToTokens(query);
    final queryTokens = aliases.expandTokens([
      ...rawQueryTokens,
      ...aliases.phraseTokens(query),
    ]).toSet();
    if (queryTokens.isEmpty) return const [];

    var records = await store.list(type: type, tags: tags);
    if (!includeSensitive) {
      records = records.where((r) => !r.sensitive).toList();
    }
    if (records.isEmpty) return const [];

    // Document tokens: stemmed (raw) and alias-expanded.
    final docs = <_Doc>[];
    for (final record in records) {
      final raw = normalizeToTokens(_docText(record)).toSet();
      docs.add(
        _Doc(
          record: record,
          rawTokens: raw,
          expandedTokens: aliases.expandTokens(raw.toList()).toSet(),
        ),
      );
    }

    // BM25 statistics.
    final docCount = docs.length;
    final avgLength =
        docs.map((d) => d.expandedTokens.length).reduce((a, c) => a + c) /
        docCount;
    final docFreq = <String, int>{};
    for (final doc in docs) {
      for (final token in doc.expandedTokens) {
        docFreq[token] = (docFreq[token] ?? 0) + 1;
      }
    }

    double idf(String token) {
      final df = docFreq[token] ?? 0;
      return math.log(1 + (docCount - df + 0.5) / (df + 0.5));
    }

    final rawQuerySet = rawQueryTokens.toSet();
    final hits = <MemorySearchHit>[];
    for (final doc in docs) {
      var score = 0.0;
      final dl = doc.expandedTokens.length.toDouble();
      final norm = avgLength == 0 ? 1.0 : dl / avgLength;
      for (final token in queryTokens) {
        if (!doc.expandedTokens.contains(token)) continue;
        score += idf(token) * (k1 + 1) / (1 + k1 * (1 - b + b * norm));
      }
      if (score <= 0) continue;

      final exact = normalizeMemoryText(doc.record.text) == normalizedQuery;
      final rawHit = rawQuerySet.any(doc.rawTokens.contains);
      final kind = exact
          ? MemoryMatchKind.exact
          : rawHit
          ? _rawMatchKind(rawQuerySet, doc.rawTokens)
          : MemoryMatchKind.alias;

      hits.add(
        MemorySearchHit(
          record: doc.record,
          score: score * _boost(doc.record),
          kind: exact ? MemoryMatchKind.exact : kind,
        ),
      );
    }

    hits.sort((a, b) {
      final byScore = b.score.compareTo(a.score);
      if (byScore != 0) return byScore;
      return a.record.id.compareTo(b.record.id); // deterministic tie-break
    });
    return hits.length > limit ? hits.sublist(0, limit) : hits;
  }

  /// Token vs lemma: true when the query token literally appears in the
  /// document (before stemming), false when only the stem matched.
  MemoryMatchKind _rawMatchKind(Set<String> rawQuery, Set<String> rawDoc) {
    final literal = rawQuery.any(rawDoc.contains);
    return literal ? MemoryMatchKind.token : MemoryMatchKind.lemma;
  }

  double _boost(MemoryRecord record) {
    var boost = 1 + 0.4 * (record.importance - 0.5);
    final level = record.note?.level ?? 1;
    boost *= 1 + 0.05 * (level - 1);
    final date = DateTime.tryParse(record.date);
    if (date != null) {
      final ageDays = DateTime.now().toUtc().difference(date.toUtc()).inDays;
      if (ageDays > 0) boost *= 1 + 0.1 * math.exp(-ageDays / 30.0);
    }
    return boost;
  }

  String _docText(MemoryRecord record) => [
    record.text,
    record.tags.join(' '),
    record.area,
    record.note?.topics.join(' ') ?? '',
    record.question?.topics.join(' ') ?? '',
    record.answer?.topics.join(' ') ?? '',
  ].where((s) => s.isNotEmpty).join(' ');
}

class _Doc {
  final MemoryRecord record;
  final Set<String> rawTokens;
  final Set<String> expandedTokens;

  _Doc({
    required this.record,
    required this.rawTokens,
    required this.expandedTokens,
  });
}

/// Convenience entry on the store: `store.search('как меня зовут')`.
extension MemorySearchOnStore on KBMemoryStore {
  Future<List<MemorySearchHit>> search(
    String query, {
    int limit = 20,
    String? type,
    List<String>? tags,
    bool includeSensitive = true,
    MemoryAliases aliases = const MemoryAliases(),
  }) => MemorySearch(this, aliases: aliases).search(
    query,
    limit: limit,
    type: type,
    tags: tags,
    includeSensitive: includeSensitive,
  );
}
