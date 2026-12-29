/// SQLite-backed embedding cache and vector nearest-neighbour lookup for
/// memory records (POC, issue #8).
///
/// Additive and opt-in: nothing here is used by the default lexical
/// [MemorySearch]. Vectors live in a sidecar SQLite database keyed by
/// (record id, provider id) and invalidated by the record's content
/// fingerprint — a changed note is re-embedded, an unchanged one is skipped.
library;

import 'dart:math' as math;
import 'dart:typed_data';

import 'package:sqlite3/sqlite3.dart';

import '../storage/kb_memory_store.dart';
import 'memory_embedding_provider.dart';

/// What [MemoryEmbeddingIndex.indexAll] did.
class MemoryEmbeddingIndexReport {
  final int total;
  final int embedded;
  final int skipped;
  final Duration elapsed;

  const MemoryEmbeddingIndexReport({
    required this.total,
    required this.embedded,
    required this.skipped,
    required this.elapsed,
  });

  double get msPerNote =>
      embedded == 0 ? 0 : elapsed.inMicroseconds / 1000.0 / embedded;

  @override
  String toString() =>
      'indexed=$embedded/$total skipped=$skipped '
      'elapsed=${elapsed.inMilliseconds}ms (${msPerNote.toStringAsFixed(1)} ms/note)';
}

/// One vector hit: record id + cosine similarity.
class MemoryVectorHit {
  final String id;
  final double score;

  const MemoryVectorHit(this.id, this.score);
}

/// Embedding cache + cosine search over a [KBMemoryStore].
class MemoryEmbeddingIndex {
  MemoryEmbeddingIndex(this.store, this.provider, {required this.dbPath});

  final KBMemoryStore store;
  final MemoryEmbeddingProvider provider;
  final String dbPath;

  static const String _table = 'mem_embeddings';

  Database? _db;

  Database get _database {
    final existing = _db;
    if (existing != null) return existing;
    final db = sqlite3.open(dbPath);
    db.execute('''
      CREATE TABLE IF NOT EXISTS $_table (
        id TEXT NOT NULL,
        model TEXT NOT NULL,
        fingerprint TEXT NOT NULL,
        dim INTEGER NOT NULL,
        vector BLOB NOT NULL,
        PRIMARY KEY (id, model)
      )
    ''');
    _db = db;
    return db;
  }

  /// Embeds every record whose text fingerprint changed since the last
  /// index pass (or all of them with [rebuild]).
  Future<MemoryEmbeddingIndexReport> indexAll({bool rebuild = false}) async {
    final sw = Stopwatch()..start();
    final records = await store.list();
    final db = _database;
    if (rebuild) {
      db.execute('DELETE FROM $_table WHERE model = ?', [provider.id]);
    }
    final known = <String, String>{};
    for (final row in db.select(
      'SELECT id, fingerprint FROM $_table WHERE model = ?',
      [provider.id],
    )) {
      known[row['id'] as String] = row['fingerprint'] as String;
    }
    var embedded = 0;
    var skipped = 0;
    for (final record in records) {
      final fingerprint = memoryTextFingerprint(record.text);
      if (known[record.id] == fingerprint) {
        skipped++;
        continue;
      }
      final vector = await provider.embedDocument(record.text);
      db.execute(
        'INSERT OR REPLACE INTO $_table (id, model, fingerprint, dim, vector) '
        'VALUES (?, ?, ?, ?, ?)',
        [record.id, provider.id, fingerprint, vector.length, _encode(vector)],
      );
      embedded++;
    }
    sw.stop();
    return MemoryEmbeddingIndexReport(
      total: records.length,
      embedded: embedded,
      skipped: skipped,
      elapsed: sw.elapsed,
    );
  }

  /// Top-[limit] records by cosine similarity to [queryVector].
  Future<List<MemoryVectorHit>> nearest(
    List<double> queryVector, {
    int limit = 20,
  }) async {
    final db = _database;
    final queryNorm = _norm(queryVector);
    if (queryNorm == 0) return const [];
    final hits = <MemoryVectorHit>[];
    for (final row in db.select(
      'SELECT id, vector FROM $_table WHERE model = ? AND dim = ?',
      [provider.id, queryVector.length],
    )) {
      final vector = _decode(row['vector'] as Uint8List);
      if (vector.length != queryVector.length) continue;
      final score = _dot(queryVector, vector) / (queryNorm * _norm(vector));
      hits.add(MemoryVectorHit(row['id'] as String, score));
    }
    hits.sort((a, b) => b.score.compareTo(a.score));
    return hits.length > limit ? hits.sublist(0, limit) : hits;
  }

  /// The record ids that currently hold a vector for this provider.
  Set<String> indexedIds() => {
    for (final row in _database.select(
      'SELECT id FROM $_table WHERE model = ?',
      [provider.id],
    ))
      row['id'] as String,
  };

  /// Closes the sidecar database only. The provider is owned by the
  /// caller: an engine may be shared by several indexes/stores.
  Future<void> close() async {
    _db?.close();
    _db = null;
  }

  static Uint8List _encode(List<double> vector) {
    final data = Float32List.fromList(vector);
    return Uint8List.view(data.buffer, data.offsetInBytes, data.lengthInBytes);
  }

  static List<double> _decode(Uint8List bytes) {
    final data = Float32List.view(
      bytes.buffer,
      bytes.offsetInBytes,
      bytes.lengthInBytes ~/ 4,
    );
    return List<double>.of(data);
  }

  static double _dot(List<double> a, List<double> b) {
    var sum = 0.0;
    for (var i = 0; i < a.length; i++) {
      sum += a[i] * b[i];
    }
    return sum;
  }

  static double _norm(List<double> v) {
    var sum = 0.0;
    for (final x in v) {
      sum += x * x;
    }
    return sum == 0 ? 0 : math.sqrt(sum);
  }
}
