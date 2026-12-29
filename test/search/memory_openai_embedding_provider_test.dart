import 'dart:convert';

import 'package:flutter_agent_memory/flutter_agent_memory.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

/// Issue #9: OpenAI-compatible embeddings provider (server-side or
/// client-side) — request shape, vector decoding, error paths.
void main() {
  test(
    'embed posts {model, input} to /embeddings and decodes the vector',
    () async {
      late http.Request seen;
      final mock = MockClient((request) async {
        seen = request;
        return http.Response(
          jsonEncode({
            'data': [
              {
                'embedding': [0.1, 0.2, 0.3],
              },
            ],
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });
      final provider = MemoryOpenAiEmbeddingProvider(
        endpoint: 'https://api.example/v1/',
        model: 'text-embedding-test',
        apiKey: 'k-123',
        httpClient: mock,
      );

      final doc = await provider.embedDocument('машина и шины');
      expect(doc, [0.1, 0.2, 0.3]);
      expect(provider.dimension, 3);
      expect(seen.url.toString(), 'https://api.example/v1/embeddings');
      expect(seen.headers['authorization'], 'Bearer k-123');
      final body = jsonDecode(seen.body) as Map<String, dynamic>;
      expect(body['model'], 'text-embedding-test');
      expect(body['input'], 'машина и шины');

      final query = await provider.embedQuery('шины');
      expect(query, doc);
      expect(provider.id, contains('text-embedding-test'));
      await provider.close();
    },
  );

  test('a non-2xx response throws StateError', () async {
    final mock = MockClient(
      (_) async => http.Response('{"error":"bad key"}', 401),
    );
    final provider = MemoryOpenAiEmbeddingProvider(
      endpoint: 'https://api.example/v1',
      model: 'm',
      httpClient: mock,
    );
    await expectLater(provider.embedQuery('x'), throwsA(isA<StateError>()));
    await provider.close();
  });

  test('an empty embedding is an error, not an empty vector', () async {
    final mock = MockClient(
      (_) async => http.Response(
        jsonEncode({
          'data': [
            {'embedding': <double>[]},
          ],
        }),
        200,
      ),
    );
    final provider = MemoryOpenAiEmbeddingProvider(
      endpoint: 'https://api.example/v1',
      model: 'm',
      httpClient: mock,
    );
    await expectLater(provider.embedDocument('x'), throwsA(isA<StateError>()));
    await provider.close();
  });
}
