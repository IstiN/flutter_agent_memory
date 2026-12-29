/// OpenAI-compatible remote embedding provider (issue #9): `POST
/// {endpoint}/embeddings` with `{model, input}` — the same `baseUrl` +
/// key pattern the host already uses for LLM providers.
///
/// Web-safe (`package:http`, no `dart:io`). Used both server-side (the
/// memory service can embed through an API endpoint instead of a local
/// model) and client-side (`embeddings.mode: local` with `endpoint` set).
library;

import 'dart:convert';

import 'package:http/http.dart' as http;

import 'memory_embedding_provider.dart';

/// Embedding provider backed by an OpenAI-compatible `/embeddings` route.
class MemoryOpenAiEmbeddingProvider implements MemoryEmbeddingProvider {
  MemoryOpenAiEmbeddingProvider({
    required String endpoint,
    required this.model,
    this.apiKey,
    int? dimension,
    http.Client? httpClient,
    this.timeout = const Duration(seconds: 30),
    Map<String, String>? extraHeaders,
  }) : _endpoint = endpoint.replaceAll(RegExp(r'/+$'), ''),
       _dimension = dimension,
       _http = httpClient ?? http.Client(),
       _extraHeaders = extraHeaders ?? const {};

  final String _endpoint;
  final String model;
  final String? apiKey;
  final Duration timeout;
  final http.Client _http;
  final Map<String, String> _extraHeaders;
  int? _dimension;

  @override
  String get id => 'openai-embed:$model@$_endpoint';

  @override
  int get dimension => _dimension ?? 0;

  @override
  Future<List<double>> embedDocument(String text) => embed(text);

  @override
  Future<List<double>> embedQuery(String query) => embed(query);

  /// Embeds one input; queries and documents use the same endpoint call
  /// (the model's own prefixing, if any, is the caller's concern).
  Future<List<double>> embed(String input) async {
    final uri = Uri.parse('$_endpoint/embeddings');
    final response = await _http
        .post(
          uri,
          headers: {
            'content-type': 'application/json',
            if (apiKey != null && apiKey!.isNotEmpty)
              'authorization': 'Bearer $apiKey',
            ..._extraHeaders,
          },
          body: jsonEncode({'model': model, 'input': input}),
        )
        .timeout(timeout);
    final text = utf8.decode(response.bodyBytes);
    if (response.statusCode >= 400) {
      throw StateError(
        'embeddings endpoint ${response.statusCode}: ${text.length > 300 ? '${text.substring(0, 300)}…' : text}',
      );
    }
    final json = jsonDecode(text) as Map<String, dynamic>;
    final data = (json['data'] as List?)?.firstOrNull as Map?;
    final embedding = (data?['embedding'] as List?) ?? const [];
    if (embedding.isEmpty) {
      throw StateError('embeddings endpoint returned no vector');
    }
    final vector = [for (final v in embedding) (v as num).toDouble()];
    _dimension ??= vector.length;
    return vector;
  }

  @override
  Future<void> close() async => _http.close();
}
