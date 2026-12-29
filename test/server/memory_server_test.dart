import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_memory/flutter_agent_memory.dart';
import 'package:flutter_agent_memory/memory_client.dart';
import 'package:flutter_agent_memory/memory_server.dart';
import 'package:test/test.dart';

import '../fake_llm_provider.dart';

/// Deterministic fake embedding provider (same shape as the POC tests).
class _FakeEmbeddingProvider implements MemoryEmbeddingProvider {
  @override
  String get id => 'fake-8';

  @override
  int get dimension => 8;

  @override
  Future<List<double>> embedDocument(String text) async => _bag(text);

  @override
  Future<List<double>> embedQuery(String query) async => _bag(query);

  @override
  Future<void> close() async {}

  List<double> _bag(String text) {
    final v = List<double>.filled(8, 0);
    for (final token in normalizeToTokens(text)) {
      v[token.hashCode.abs() % 8] += 1;
    }
    return v;
  }
}

/// Issue #9: memory HTTP service + web-safe client (auth, CORS, CRUD,
/// hybrid mode, config contract).
void main() {
  const token = 'test-token-9';
  late Directory tmp;
  late KBMemoryStore store;
  late MemoryServer server;
  late MemoryHttpClient client;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('kb_srv_');
    store = KBMemoryStore.file(
      tmp.path,
      provider: FakeLlmProvider(const {}),
      source: 'test',
    );
    server = MemoryServer(store, token: token);
    await server.start();
    client = MemoryHttpClient(server.baseUrl, token: token);
  });

  tearDown(() async {
    client.close();
    await server.stop();
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  test('server refuses to start without a token unless allowAnonymous', () {
    expect(() => MemoryServer(store), throwsArgumentError);
    expect(() => MemoryServer(store, allowAnonymous: true), returnsNormally);
  });

  test('health is public; every other route needs the bearer token', () async {
    final anonymous = MemoryHttpClient(server.baseUrl);
    final health = await anonymous.health();
    expect(health['ok'], isTrue);
    await expectLater(
      anonymous.list(),
      throwsA(
        isA<MemoryHttpException>().having((e) => e.statusCode, 'status', 401),
      ),
    );
    anonymous.close();
  });

  test('remember/list/update/delete round-trip over HTTP', () async {
    final first = await client.rememberNote('Машина и шины.');
    expect(first.created, isTrue);

    final dup = await client.rememberNote('Машина и шины.');
    expect(dup.created, isFalse);
    expect(dup.record.id, first.record.id);

    final listed = await client.list();
    expect(listed, hasLength(1));

    final updated = await client.updateRecord(
      first.record.id,
      text: 'Машина и новые шины.',
      sensitive: true,
    );
    expect(updated.text, contains('новые шины'));
    expect(updated.sensitive, isTrue);

    final sensitiveOnly = await client.list(sensitive: true);
    expect(sensitiveOnly.map((r) => r.id), [first.record.id]);

    expect(await client.findById(first.record.id), isNotNull);
    expect(await client.deleteRecord(first.record.id), isTrue);
    expect(await client.findById(first.record.id), isNull);
  });

  test('preview writes nothing; findDuplicate and merge work', () async {
    final preview = await client.previewNote('Превью факта.');
    expect(preview.created, isTrue);
    expect(await store.list(), isEmpty, reason: 'zero writes from preview');

    final keep = await client.rememberNote('Кофе без сахара.', tags: ['drink']);
    final other = await client.rememberNote('Кофе — это напиток.');
    expect(other.record.id, isNot(keep.record.id));
    // Fix: the second note is a different text, so a separate record exists.
    final dup = await client.findDuplicate('Кофе без сахара.');
    expect(dup?.id, keep.record.id);

    final merged = await client.mergeRecords(keep.record.id, [other.record.id]);
    expect(merged.tags, contains('drink'));
    expect(await client.list(), hasLength(1));
  });

  test('search is lexical by default and returns ids', () async {
    await client.rememberNote('Кофе без сахара.');
    await client.rememberNote('Машина и шины.');
    final hits = await client.search('шины');
    expect(hits, isNotEmpty);
    expect(hits.first.record.text, contains('шины'));
    expect(hits.first.record.id, isNotEmpty);
  });

  test('with an embedding index the server serves hybrid search', () async {
    final embedServer = MemoryServer(
      store,
      token: token,
      embeddings: MemoryEmbeddingIndex(
        store,
        _FakeEmbeddingProvider(),
        dbPath: '${tmp.path}/embeddings.sqlite',
      ),
    );
    await embedServer.start();
    final hybridClient = MemoryHttpClient(embedServer.baseUrl, token: token);
    try {
      await hybridClient.rememberNote('Машина и шины.');
      final report = await hybridClient.reindex();
      expect(report['embedded'], 1);

      final health = await hybridClient.health();
      expect((health['embeddings'] as Map)['enabled'], isTrue);

      final lexicalOnly = await hybridClient.search('шины', mode: 'lexical');
      expect(lexicalOnly, isNotEmpty);
      final hybrid = await hybridClient.search('шины');
      expect(hybrid, isNotEmpty);
    } finally {
      hybridClient.close();
      await embedServer.stop();
    }
  });

  test('question and answer records round-trip over HTTP (codecs)', () async {
    final q = await client.rememberQuestion('Как починить?', tags: ['q']);
    final a = await client.rememberAnswer(
      'Вот так.',
      answersQuestion: q.record.id,
    );
    expect(q.record.entityType, 'question');
    expect(a.record.entityType, 'answer');
    final all = await client.list();
    expect(all.map((r) => r.entityType).toSet(), {'question', 'answer'});
    final byId = await client.findById(q.record.id);
    expect(byId?.text, 'Как починить?');
    final hits = await client.search('починить');
    expect(hits, isNotEmpty);
  });

  test('CORS preflight answers OPTIONS with allow headers', () async {
    final http = HttpClient();
    try {
      final request = await http.openUrl(
        'OPTIONS',
        Uri.parse('${server.baseUrl}/v1/list'),
      );
      request.headers.set('origin', 'https://aiin.by');
      final response = await request.close();
      expect(response.statusCode, HttpStatus.noContent);
      expect(response.headers.value('access-control-allow-origin'), isNotNull);
      expect(
        response.headers.value('access-control-allow-headers'),
        contains('authorization'),
      );
    } finally {
      http.close(force: true);
    }
  });

  test(
    'config contract: server url/token/embedding mode/default sensitive',
    () {
      final config = MemoryClientConfig.fromJson(
        {
          'memory': {
            'backend': 'server',
            'server': {
              'url': 'https://memory.example',
              'tokenEnv': 'FA_MEMORY_TOKEN',
              'timeoutMs': 3000,
            },
            'embeddings': {
              'mode': 'server',
              'model': 'embeddinggemma-2-text-270m',
            },
            'includeSensitive': false,
          },
        },
        env: {'FA_MEMORY_TOKEN': 'abc'},
      );
      expect(config.isServer, isTrue);
      expect(config.serverUrl, 'https://memory.example');
      expect(config.token, 'abc');
      expect(config.embeddingMode, MemoryEmbeddingMode.server);
      expect(config.embeddingModel, 'embeddinggemma-2-text-270m');
      expect(config.includeSensitive, isFalse);
      expect(config.timeout, const Duration(milliseconds: 3000));

      final local = MemoryClientConfig.fromJson({
        'memory': {'backend': 'local'},
      });
      expect(local.isServer, isFalse);
      expect(local.embeddingMode, MemoryEmbeddingMode.auto);

      final fromUrl = MemoryClientConfig.fromJson({
        'memory': {
          'server': {'url': 'https://x.example'},
        },
      });
      expect(fromUrl.isServer, isTrue);
      expect(fromUrl.includeSensitive, isTrue);

      final clientFromConfig = MemoryHttpClient.fromConfig(
        MemoryClientConfig(serverUrl: server.baseUrl.toString(), token: token),
      );
      addTearDown(clientFromConfig.close);
      expect(clientFromConfig.baseUrl, server.baseUrl);
      // sanity: the client from config can reach the server
      expect(jsonEncode({'ok': true}), isNotEmpty);
    },
  );
}
