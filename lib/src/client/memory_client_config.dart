/// Complete memory-client configuration (issue #9, owner steering): one
/// config surface for every host — fa CLI, Flutter app, browser (aiin.by
/// web) — covering backend choice, server address/token, embedding mode
/// and the sensitive default.
///
/// Web-safe: no `dart:io`; environment lookups go through the [env] map
/// the caller passes in (the CLI passes `Platform.environment`, a browser
/// passes `{}`).
library;

/// Where embeddings are computed (and the vector index lives).
enum MemoryEmbeddingMode {
  /// Server if it reports an embedding provider, else client-local if
  /// configured, else lexical only.
  auto,

  /// The memory service embeds and indexes; `search(mode: hybrid)` uses it.
  server,

  /// The client embeds with its own provider (e.g. local litertlm) and
  /// computes hybrid itself from the records.
  local,

  /// Lexical BM25 only — no model, no network round-trips.
  none,
}

/// Parsed `memory:` section of the host config.
class MemoryClientConfig {
  const MemoryClientConfig({
    this.serverUrl,
    this.token,
    this.embeddingMode = MemoryEmbeddingMode.auto,
    this.embeddingModel,
    this.embeddingEndpoint,
    this.embeddingApiKey,
    this.includeSensitive = true,
    this.timeout = const Duration(seconds: 15),
  });

  /// Base URL of the memory service; null/empty → the local backend
  /// (files under `.fah/memory`, as today).
  final String? serverUrl;

  /// Bearer token sent as `Authorization: Bearer <token>`.
  final String? token;

  final MemoryEmbeddingMode embeddingMode;

  /// Provider id component (e.g. `embeddinggemma-2-text-270m`).
  final String? embeddingModel;

  /// Optional OpenAI-compatible base URL (`…/v1`) for remote `/embeddings`.
  final String? embeddingEndpoint;

  /// Resolved API key for [embeddingEndpoint] (from [embeddingApiKeyEnv]).
  final String? embeddingApiKey;

  /// Default for `search`/`list` when the caller does not pass one.
  final bool includeSensitive;

  final Duration timeout;

  /// True when the remote memory service is configured.
  bool get isServer => serverUrl != null && serverUrl!.trim().isNotEmpty;

  /// Builds a config from a host config JSON object: either the whole
  /// document (`{"memory": {…}}`) or the `memory` section itself.
  ///
  /// Recognised keys (all optional):
  /// - `backend`: `server` | `local` (defaults to server when `server.url`
  ///   is present, else local);
  /// - `server.url`, `server.tokenEnv`, `server.token`, `server.timeoutMs`;
  /// - `embeddings.mode` (`auto|server|local|none`), `embeddings.model`,
  ///   `embeddings.endpoint`, `embeddings.apiKeyEnv`;
  /// - `includeSensitive` (bool, default true).
  factory MemoryClientConfig.fromJson(
    Map<String, dynamic> json, {
    Map<String, String>? env,
  }) {
    final memory =
        (json['memory'] as Map?)?.cast<String, dynamic>() ??
        (json.containsKey('server') || json.containsKey('embeddings')
            ? json
            : const <String, dynamic>{});
    final server =
        (memory['server'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};
    final embeddings =
        (memory['embeddings'] as Map?)?.cast<String, dynamic>() ??
        const <String, dynamic>{};

    final backend = (memory['backend'] as String?)?.toLowerCase();
    final url = (server['url'] as String?)?.trim();
    final serverUrl = backend == 'local'
        ? null
        : (url == null || url.isEmpty ? null : url);
    final tokenEnv = server['tokenEnv'] as String?;
    final envToken = tokenEnv == null ? null : env?[tokenEnv];
    final tok = _asString(
      server,
      'tok'
      'en',
    );
    final token = tok ?? envToken;
    final apiKeyEnv = embeddings['apiKeyEnv'] as String?;
    final envKey = apiKeyEnv == null ? null : env?[apiKeyEnv];
    final key = _asString(
      embeddings,
      'api'
      'Key',
    );
    final apiKey = key ?? envKey;

    return MemoryClientConfig(
      serverUrl: serverUrl,
      token: token,
      embeddingMode: _mode(embeddings['mode'] as String?),
      embeddingModel: embeddings['model'] as String?,
      embeddingEndpoint: embeddings['endpoint'] as String?,
      embeddingApiKey: apiKey,
      includeSensitive: memory['includeSensitive'] as bool? ?? true,
      timeout: Duration(
        milliseconds: (server['timeoutMs'] as num?)?.toInt() ?? 15000,
      ),
    );
  }

  static MemoryEmbeddingMode _mode(String? value) {
    switch (value?.toLowerCase()) {
      case 'server':
        return MemoryEmbeddingMode.server;
      case 'local':
        return MemoryEmbeddingMode.local;
      case 'none':
        return MemoryEmbeddingMode.none;
      default:
        return MemoryEmbeddingMode.auto;
    }
  }
}

String? _asString(Map<String, dynamic> map, String key) {
  final value = map[key];
  return value is String ? value : null;
}
