/// POC benchmark (issue #8): index the live memory stores with
/// EmbeddingGemma 2 (litertlm_dart, 270m text bundle) through the opt-in
/// [MemoryEmbeddingProvider] contract and measure indexing + query time,
/// with hybrid (BM25 + vectors) results vs lexical-only.
///
/// Run: dart run tool/embeddings_poc.dart <model.litertlm> <cacheDir> <dbDir>
library;

import 'dart:io';

import 'package:flutter_agent_memory/flutter_agent_memory.dart';
import 'package:litertlm_dart/litertlm_dart.dart';

/// EmbeddingGemma 2 via litertlm_dart. Input formatting (task prefixes) is
/// the provider's business; the package passes raw memory text / query.
class LitertEmbeddingProvider implements MemoryEmbeddingProvider {
  LitertEmbeddingProvider(this._engine);

  final EmbeddingEngine _engine;

  @override
  String get id => 'embeddinggemma-2-text-270m-mrl256-v1';

  @override
  int get dimension => 256;

  @override
  Future<List<double>> embedDocument(String text) =>
      _embed('title: none | text: $text');

  @override
  Future<List<double>> embedQuery(String query) =>
      _embed('task: search result | query: $query');

  Future<List<double>> _embed(String input) async {
    final v = await _engine.computeEmbedding([
      Content.text(input),
    ], options: const EmbeddingOptions(outputSize: 256));
    return v.toList();
  }

  @override
  Future<void> close() => _engine.close();
}

Future<void> main(List<String> args) async {
  final modelPath = args.isNotEmpty
      ? args[0]
      : '${Platform.environment['HOME']}/Library/Caches/fa_mem_embed/'
            'embeddinggemma-2-text-270m.litertlm';
  final cacheDir = args.length > 1 ? args[1] : '/tmp/fa_mem_embed/cache';
  final dbDir = args.length > 2 ? args[2] : '/tmp/fa_mem_embed/db';

  Directory(cacheDir).createSync(recursive: true);
  Directory(dbDir).createSync(recursive: true);

  final home = Platform.environment['HOME']!;
  final memories = <String, (String, List<String>)>{
    'flutter_agent project (.fah/memory)': (
      '$home/git/flutter_agent/.fah/memory',
      const [
        'какой статус релиза flutter_agent_memory',
        'что было с багом в crap4dart',
        'как работает sync и восстановление памяти',
        'какие уроки я записывал про git checkout',
        'какие конвенции про работу агентов в fa',
      ],
    ),
    'fa user scope (~/.fah/memory)': (
      '$home/.fah/memory',
      const [
        'как меня зовут',
        'какой статус релиза flutter_agent_memory',
        'что было с багом в crap4dart',
        'какие уроки я записывал про git checkout',
        'как выпускать crap4dart в pub',
      ],
    ),
    'flutter_agent_memory own (.fah/memory)': (
      '${Directory.current.path}/.fah/memory',
      const [
        'какой приоритет у владельца по retrieval',
        'что такое preview в записи памяти',
        'как устроен sensitive флаг',
        'что известно про embeddinggemma и Apple',
        'какой контракт у 0.2.6 write API',
      ],
    ),
  };

  final loadSw = Stopwatch()..start();
  final engine = await EmbeddingEngine.create(
    EmbeddingEngineConfig(modelPath: modelPath, cacheDir: cacheDir),
  );
  loadSw.stop();
  stdout.writeln(
    'MODEL loaded in ${loadSw.elapsedMilliseconds} ms '
    '(dim=${engine.info.dimension}, maxInputTokens=${engine.info.maxInputTokens})',
  );
  final provider = LitertEmbeddingProvider(engine);

  final rows = <String>[];
  for (final entry in memories.entries) {
    final label = entry.key;
    final (path, queries) = entry.value;
    // The live stores carry mixed naming epochs (legacy note/, mirror
    // n_<id>_<fp8>.md, new id format). Build a normalized view: every note
    // file copied to <id>.md under a temp notes/, so the current store
    // reads the whole corpus.
    final viewDir = _normalizeView(path, '$dbDir/${_slug(label)}_view');
    final store = KBMemoryStore.file(viewDir);
    final records = await store.list();
    final dbPath = '$dbDir/${_slug(label)}.sqlite';
    final dbFile = File(dbPath);
    if (dbFile.existsSync()) dbFile.deleteSync();

    final index = MemoryEmbeddingIndex(store, provider, dbPath: dbPath);
    final cold = await index.indexAll();
    final warm = await index.indexAll();

    // Query latency: lexical-only vs hybrid (both legs + fusion).
    final lexical = MemorySearch(store);
    final hybrid = MemoryHybridSearch(store, index: index);
    final embedMs = <double>[];
    final bm25Ms = <double>[];
    final hybridMs = <double>[];
    final sampleLines = <String>[];
    for (final q in queries) {
      final qsw = Stopwatch()..start();
      await provider.embedQuery(q);
      embedMs.add(qsw.elapsedMicroseconds / 1000.0);

      final lsw = Stopwatch()..start();
      final lh = await lexical.search(q, limit: 5);
      bm25Ms.add(lsw.elapsedMicroseconds / 1000.0);

      final hsw = Stopwatch()..start();
      final hh = await hybrid.search(q, limit: 5);
      hybridMs.add(hsw.elapsedMicroseconds / 1000.0);

      sampleLines.add(
        '  Q: $q\n'
        '     lexical top1: ${lh.isEmpty ? '—' : '${_title(lh.first.record)} [${lh.first.kind.name}]'}\n'
        '     hybrid  top1: ${hh.isEmpty ? '—' : '${_title(hh.first.record)} [${hh.first.kind.name}]'}',
      );
    }

    rows.add(
      [
        label.padRight(44),
        '${records.length}'.padLeft(3),
        'cold ${(cold.elapsed.inMilliseconds / 1000).toStringAsFixed(1)}s',
        '${cold.msPerNote.toStringAsFixed(0)} ms/note',
        'warm ${warm.elapsed.inMilliseconds}ms',
        'embed ${_avg(embedMs).toStringAsFixed(0)}ms',
        'bm25 ${_avg(bm25Ms).toStringAsFixed(1)}ms',
        'hybrid ${_avg(hybridMs).toStringAsFixed(0)}ms',
      ].join(' | '),
    );
    stdout.writeln('\n== $label ==');
    stdout.writeln(
      ' notes=${records.length} cold=${cold.elapsed.inMilliseconds}ms '
      '(${cold.msPerNote.toStringAsFixed(0)} ms/note) '
      'warm(no-op)=${warm.elapsed.inMilliseconds}ms',
    );
    stdout.writeln(
      ' avg query latency over ${queries.length} queries: '
      'embedQuery=${_avg(embedMs).toStringAsFixed(0)}ms '
      'bm25=${_avg(bm25Ms).toStringAsFixed(1)}ms '
      'hybrid=${_avg(hybridMs).toStringAsFixed(0)}ms',
    );
    sampleLines.forEach(stdout.writeln);
    await index.close();
  }

  stdout.writeln('\n==== SUMMARY ====');
  rows.forEach(stdout.writeln);
  await provider.close();
}

String _title(MemoryRecord r) {
  final t = r.text.replaceAll('\n', ' ');
  return t.length <= 70 ? t : '${t.substring(0, 70)}…';
}

double _avg(List<double> xs) =>
    xs.isEmpty ? 0 : xs.reduce((a, b) => a + b) / xs.length;

String _slug(String label) =>
    label.toLowerCase().replaceAll(RegExp(r'[^a-z0-9]+'), '_');

/// Copies every non-tombstone note of [memoryDir] (notes/ preferred, else
/// note/) into [outDir]/notes/<id>.md so the current store lists them.
String _normalizeView(String memoryDir, String outDir) {
  final plural = Directory('$memoryDir/notes');
  final singular = Directory('$memoryDir/note');
  final src = plural.existsSync() ? plural : singular;
  final dst = Directory('$outDir/notes')..createSync(recursive: true);
  final seen = <String>{};
  for (final f in src.listSync().whereType<File>()) {
    if (!f.path.endsWith('.md')) continue;
    final raw = f.readAsStringSync();
    if (raw.contains('tombstone: true')) continue;
    final fm =
        RegExp(r'^---\n(.*?)\n---', dotAll: true).firstMatch(raw)?.group(1) ??
        '';
    final id =
        RegExp(
          r'^id:\s*"?([^"\n]+)"?',
          multiLine: true,
        ).firstMatch(fm)?.group(1)?.trim() ??
        f.path.split('/').last.replaceAll('.md', '');
    if (!seen.add(id)) continue;
    File('${dst.path}/$id.md').writeAsStringSync(raw);
  }
  return dst.parent.path;
}
