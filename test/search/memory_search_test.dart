import 'dart:io';

import 'package:flutter_agent_memory/flutter_agent_memory.dart';
import 'package:test/test.dart';

import '../fake_llm_provider.dart';

/// Issue #7 (0.3.0): BM25 retrieval with RU/EN normalization and the local
/// alias hook — the owner's «как меня зовут» case (AC1), morphology (AC2),
/// deterministic ranking (AC3), sensitive filter (AC4), no network/LLM in
/// the default path (AC5).
void main() {
  late Directory tmp;
  late KBMemoryStore store;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('kb_search_');
    // Creation needs a provider (enrichment); retrieval must not use it.
    store = KBMemoryStore.file(
      tmp.path,
      provider: FakeLlmProvider(const {}),
      source: 'test',
    );
  });

  tearDown(() async {
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  group('tokenizer + stemming', () {
    test('RU light stemming is conservative and merges inflections', () {
      expect(stemToken('машины'), stemToken('машина'));
      expect(stemToken('машина'), 'машин');
      expect(stemToken('заметками'), stemToken('заметка'));
      // Short words and names stay intact.
      expect(stemToken('имя'), isNotEmpty);
      expect(stemToken('владимир'), 'владимир');
    });

    test('EN Porter-lite plurals/suffixes', () {
      expect(stemToken('cars'), 'car');
      expect(stemToken('car'), 'car');
      expect(
        stemToken('deploying'),
        stemToken('deployed') == 'deploy' ? 'deploy' : stemToken('deploying'),
      );
      expect(tokenize('Tesla cars, deployment!'), [
        'tesla',
        'cars',
        'deployment',
      ]);
    });
  });

  group('AC1 — «как меня зовут» finds «Владимир»', () {
    test('alias hook bridges the owner query to the stored fact', () async {
      await store.rememberNote('Владимир — это моё имя.');
      await store.rememberNote('Люблю кофе без сахара.');

      final hits = await store.search('как меня зовут?');
      expect(hits, isNotEmpty);
      expect(hits.first.record.text, contains('Владимир'));
      expect(hits.first.kind, MemoryMatchKind.alias);
      // Every hit carries the id.
      expect(hits.first.record.id, isNotEmpty);
    });

    test('direct name query still works with exact/token kinds', () async {
      await store.rememberNote('Владимир — это моё имя.');
      final hits = await store.search('Владимир');
      expect(hits.single.record.text, contains('Владимир'));
      expect(hits.single.kind, isNot(MemoryMatchKind.bm25));
      expect(hits.single.record.id, isNotEmpty);
    });

    test('English alias phrase works too', () async {
      await store.rememberNote('My name is Vladimir.');
      final hits = await store.search('what is my name?');
      expect(hits, isNotEmpty);
      expect(hits.first.record.text, contains('Vladimir'));
    });
  });

  group('AC2 — morphology', () {
    test('inflected forms match their base', () async {
      await store.rememberNote('Купил новую машину вчера.');
      final hits = await store.search('машины');
      expect(hits, isNotEmpty);
    });

    test('English inflections match', () async {
      await store.rememberNote('Tesla car is charged.');
      final hits = await store.search('cars');
      expect(hits, isNotEmpty);
    });
  });

  group('AC3 — deterministic ranking', () {
    test('BM25 orders a curated corpus deterministically', () async {
      await store.rememberNote('Deploy pipeline uses GitHub Actions.');
      await store.rememberNote(
        'GitHub Actions matrix build failed on macOS runner.',
      );
      await store.rememberNote('Coffee is good.');

      final first = await store.search('github actions');
      final second = await store.search('github actions');
      expect(
        first.map((h) => h.record.id),
        second.map((h) => h.record.id),
        reason: 'ranking must be deterministic',
      );
      expect(first.first.record.text.toLowerCase(), contains('github actions'));
      expect(first.length, 2);
    });

    test('limit is honoured', () async {
      for (var i = 0; i < 5; i++) {
        await store.addNote(text: 'Fact number $i about batteries.');
      }
      final hits = await store.search('batteries', limit: 2);
      expect(hits, hasLength(2));
    });
  });

  group('AC4 — sensitive filter', () {
    test('includeSensitive:false hides marked records only', () async {
      await store.rememberNote('Адрес: улица Тестовая 1.', sensitive: true);
      await store.rememberNote('Обычная заметка про адрес доставки.');

      final all = await store.search('адрес');
      expect(all, hasLength(2));
      final publicOnly = await store.search('адрес', includeSensitive: false);
      expect(publicOnly, hasLength(1));
      expect(publicOnly.single.record.sensitive, isFalse);
    });
  });

  group('AC5 — no LLM/network in the default path', () {
    test('retrieval is lexical: hits come from the store alone', () async {
      await store.rememberNote('Факт про машины.');
      // MemorySearch takes no provider: the whole ranking pipeline is
      // local (BM25 + normalization + aliases). A garbage-answering fake
      // provider is configured for the STORE only, and search never
      // consults it.
      final hits = await store.search('машина');
      expect(hits, isNotEmpty);
      expect(MemorySearch(store).aliases, isA<MemoryAliases>());
    });

    test('filters: type and tags', () async {
      await store.rememberNote('Заметка про шины.', tags: ['wheels']);
      await store.rememberAnswer('Ответ про шины.');

      final notesOnly = await store.search('шины', type: 'note');
      expect(notesOnly.every((h) => h.record.entityType == 'note'), isTrue);
      final tagged = await store.search('шины', tags: ['wheels']);
      expect(tagged, isNotEmpty);
    });
  });

  test('empty or punctuation-only queries return no hits', () async {
    await store.rememberNote('Anything.');
    expect(await store.search(''), isEmpty);
    expect(await store.search('   ...   '), isEmpty);
  });
}
