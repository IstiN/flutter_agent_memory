import 'dart:io';

import 'package:flutter_agent_memory/flutter_agent_memory.dart';
import 'package:test/test.dart';

import '../fake_llm_provider.dart';

/// Deterministic fake embedding provider: a bag-of-tokens vector, with an
/// optional override map so a test can give a query the vector of a note
/// whose wording shares no tokens.
class FakeEmbeddingProvider implements MemoryEmbeddingProvider {
  FakeEmbeddingProvider({this.overrides = const {}});

  final Map<String, List<double>> overrides;
  int documentCalls = 0;
  int queryCalls = 0;
  bool closed = false;

  @override
  String get id => 'fake-8';

  @override
  int get dimension => 8;

  @override
  Future<List<double>> embedDocument(String text) async {
    documentCalls++;
    return overrides[text] ?? _bag(text);
  }

  @override
  Future<List<double>> embedQuery(String query) async {
    queryCalls++;
    return overrides[query] ?? _bag(query);
  }

  @override
  Future<void> close() async {
    closed = true;
  }

  List<double> _bag(String text) {
    final v = List<double>.filled(8, 0);
    for (final token in normalizeToTokens(text)) {
      v[token.hashCode.abs() % 8] += 1;
    }
    return v;
  }
}

/// POC (issue #8): opt-in embedding index + hybrid search on top of the
/// unchanged lexical default.
void main() {
  late Directory tmp;
  late KBMemoryStore store;
  late String dbPath;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('kb_emb_');
    store = KBMemoryStore.file(
      tmp.path,
      provider: FakeLlmProvider(const {}),
      source: 'test',
    );
    dbPath = '${tmp.path}/embeddings.sqlite';
  });

  tearDown(() async {
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  test('indexAll embeds once, then skips unchanged records', () async {
    await store.rememberNote('Машина и шины.');
    await store.rememberNote('Кофе без сахара.');
    final provider = FakeEmbeddingProvider();
    final index = MemoryEmbeddingIndex(store, provider, dbPath: dbPath);

    final first = await index.indexAll();
    expect(first.total, 2);
    expect(first.embedded, 2);
    expect(first.skipped, 0);

    final second = await index.indexAll();
    expect(second.embedded, 0);
    expect(second.skipped, 2);
    await index.close();
    // The provider is caller-owned; closing an index never closes it.
    expect(provider.closed, isFalse);
  });

  test('a changed record is re-embedded; its vector is persisted', () async {
    final note = await store.rememberNote('Старый текст про шины.');
    final provider = FakeEmbeddingProvider();
    final index = MemoryEmbeddingIndex(store, provider, dbPath: dbPath);
    await index.indexAll();
    expect(index.indexedIds(), {note.record.id});

    await store.updateRecord(note.record.id, text: 'Новый текст про шины.');
    final again = await index.indexAll();
    expect(again.embedded, 1);
    await index.close();

    // Re-open the same sidecar database: vectors survive.
    final reopened = MemoryEmbeddingIndex(store, provider, dbPath: dbPath);
    expect(reopened.indexedIds(), {note.record.id});
    await reopened.close();
  });

  test('nearest ranks by cosine similarity', () async {
    await store.rememberNote('Кофе без сахара.');
    await store.rememberNote('Машина и шины.');
    final provider = FakeEmbeddingProvider();
    final index = MemoryEmbeddingIndex(store, provider, dbPath: dbPath);
    await index.indexAll();
    final hits = await index.nearest(
      await provider.embedQuery('Кофе без сахара.'),
      limit: 2,
    );
    expect(hits, isNotEmpty);
    final topRecord = await store.findById(hits.first.id);
    expect(topRecord!.text, contains('Кофе'));
    await index.close();
  });

  test(
    'hybrid search adds semantic hits for wording with no token overlap',
    () async {
      await store.rememberNote('Кофе без сахара.');
      await store.rememberNote('Машина и шины.');
      // Give the query the exact vector of the coffee note while sharing no
      // tokens with it (the lexical leg finds nothing).
      final provider = FakeEmbeddingProvider(
        overrides: {
          'напиток': [1, 0, 0, 0, 0, 0, 0, 0],
          'Кофе без сахара.': [1, 0, 0, 0, 0, 0, 0, 0],
        },
      );
      final index = MemoryEmbeddingIndex(store, provider, dbPath: dbPath);
      await index.indexAll();

      final lexicalOnly = await MemorySearch(store).search('напиток');
      expect(lexicalOnly, isEmpty, reason: 'lexical default finds nothing');

      final hybrid = MemoryHybridSearch(store, index: index);
      final hits = await hybrid.search('напиток');
      expect(hits, isNotEmpty);
      expect(hits.first.record.text, contains('Кофе'));
      expect(hits.first.kind, MemoryMatchKind.semantic);
      await index.close();
    },
  );

  test(
    'without an index the hybrid search is the plain lexical search',
    () async {
      await store.rememberNote('Машина и шины.');
      final hybrid = MemoryHybridSearch(store);
      expect(hybrid.isHybrid, isFalse);
      final hits = await hybrid.search('шины');
      expect(hits, isNotEmpty);
      expect(hits.first.kind, isNot(MemoryMatchKind.semantic));
    },
  );
}
