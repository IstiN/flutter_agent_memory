/// Hybrid memory search: lexical BM25 (always available) fused with vector
/// similarity from an opt-in [MemoryEmbeddingIndex] (POC, issue #8).
///
/// The default stays thin: [MemorySearch] alone needs no provider, no
/// model, no sidecar database. Supplying an index upgrades the same query
/// to hybrid retrieval (Reciprocal Rank Fusion, k=60); vector-only hits
/// carry [MemoryMatchKind.semantic].
library;

import '../storage/kb_memory_store.dart';
import 'memory_aliases.dart';
import 'memory_embedding_index.dart';
import 'memory_search.dart';

/// Fuses lexical and vector hits into one ranked list.
class MemoryHybridSearch {
  MemoryHybridSearch(
    this.store, {
    MemoryEmbeddingIndex? index,
    this.aliases = const MemoryAliases(),
    this.rrfK = 60,
    this.vectorWeight = 1.0,
  }) : _index = index;

  final KBMemoryStore store;
  final MemoryEmbeddingIndex? _index;
  final MemoryAliases aliases;
  final int rrfK;

  /// RRF contribution multiplier for the vector leg (1.0 = equal weight).
  final double vectorWeight;

  /// True when an embedding index is attached (the vector leg runs).
  bool get isHybrid => _index != null;

  Future<List<MemorySearchHit>> search(
    String query, {
    int limit = 20,
    String? type,
    List<String>? tags,
    bool includeSensitive = true,
  }) async {
    final lexical = await MemorySearch(store, aliases: aliases).search(
      query,
      limit: limit * 3,
      type: type,
      tags: tags,
      includeSensitive: includeSensitive,
    );
    final index = _index;
    if (index == null) return lexical;

    final vectorHits = await _vectorHits(index, query, limit * 3);
    if (vectorHits.isEmpty) return lexical;

    final byId = await _recordsById(type, tags, includeSensitive);
    return _fuse(lexical, vectorHits, byId, limit);
  }

  Future<List<MemoryVectorHit>> _vectorHits(
    MemoryEmbeddingIndex index,
    String query,
    int limit,
  ) async {
    final queryVector = await index.provider.embedQuery(query);
    return index.nearest(queryVector, limit: limit);
  }

  Future<Map<String, MemoryRecord>> _recordsById(
    String? type,
    List<String>? tags,
    bool includeSensitive,
  ) async {
    var records = await store.list(type: type, tags: tags);
    if (!includeSensitive) {
      records = records.where((r) => !r.sensitive).toList();
    }
    return {for (final r in records) r.id: r};
  }

  List<MemorySearchHit> _fuse(
    List<MemorySearchHit> lexical,
    List<MemoryVectorHit> vectorHits,
    Map<String, MemoryRecord> byId,
    int limit,
  ) {
    final fused = <String, _Fused>{};
    for (var i = 0; i < lexical.length; i++) {
      final hit = lexical[i];
      fused
          .putIfAbsent(hit.record.id, () => _Fused(hit.record, hit.kind))
          .addRrf(1 / (rrfK + i + 1));
    }
    for (var i = 0; i < vectorHits.length; i++) {
      final vectorHit = vectorHits[i];
      final record = byId[vectorHit.id];
      if (record == null) continue;
      fused
          .putIfAbsent(
            vectorHit.id,
            () => _Fused(record, MemoryMatchKind.semantic),
          )
          .addRrf(
            vectorWeight / (rrfK + i + 1),
            semanticScore: vectorHit.score,
          );
    }

    final ranked = fused.values.toList()..sort(_byScoreDesc);
    final top = ranked.length > limit ? ranked.sublist(0, limit) : ranked;
    return [
      for (final f in top)
        MemorySearchHit(record: f.record, score: f.score, kind: f.kind),
    ];
  }

  static int _byScoreDesc(_Fused a, _Fused b) {
    final byScore = b.score.compareTo(a.score);
    if (byScore != 0) return byScore;
    return a.record.id.compareTo(b.record.id);
  }
}

class _Fused {
  _Fused(this.record, this.kind);

  final MemoryRecord record;
  final MemoryMatchKind kind;
  double score = 0;
  double? semanticScore;

  void addRrf(double contribution, {double? semanticScore}) {
    score += contribution;
    if (semanticScore != null) this.semanticScore = semanticScore;
  }
}
