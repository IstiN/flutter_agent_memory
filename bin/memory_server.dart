import 'dart:io';

import 'package:flutter_agent_memory/flutter_agent_memory.dart';
import 'package:flutter_agent_memory/memory_server.dart';

/// Memory HTTP service entry (issue #9).
///
/// ```sh
/// dart run bin/memory_server.dart \
///   --dir /var/lib/fa/memory --port 8787 \
///   --token-env FA_MEMORY_TOKEN \
///   [--allow-anonymous] \
///   [--embedding-endpoint https://api.example/v1 --embedding-model ... \
///    --embedding-key-env FA_KEY]
/// ```
Future<void> main(List<String> args) async {
  final flags = _parseFlags(args);
  final dir = flags['dir'];
  if (dir == null || dir.isEmpty) {
    stderr.writeln(
      'usage: memory_server --dir <memoryDir> [--port 8787] '
      '[--token <t> | --token-env <ENV>] [--allow-anonymous] '
      '[--embedding-endpoint <url> --embedding-model <m> '
      '--embedding-key-env <ENV>] [--reindex]',
    );
    exitCode = 64;
    return;
  }
  final token =
      flags['token'] ??
      (flags['token-env'] != null
          ? Platform.environment[flags['token-env']!]
          : null);
  final allowAnonymous = flags.containsKey('allow-anonymous');

  MemoryEmbeddingIndex? embeddings;
  final endpoint = flags['embedding-endpoint'];
  if (endpoint != null) {
    final key = flags['embedding-key-env'] != null
        ? Platform.environment[flags['embedding-key-env']!]
        : null;
    final provider = MemoryOpenAiEmbeddingProvider(
      endpoint: endpoint,
      model: flags['embedding-model'] ?? 'embedding-model',
      apiKey: key,
    );
    embeddings = MemoryEmbeddingIndex(
      KBMemoryStore.file(dir),
      provider,
      dbPath: flags['embedding-db'] ?? '$dir/embeddings.sqlite',
    );
    if (flags.containsKey('reindex')) {
      final report = await embeddings.indexAll();
      stdout.writeln('reindex: $report');
    }
  }

  final store = KBMemoryStore.file(dir);
  final server = MemoryServer(
    store,
    token: token,
    allowAnonymous: allowAnonymous,
    embeddings: embeddings,
  );
  // Cloud Run (and similar hosts) pass the port via $PORT.
  final port =
      int.tryParse(flags['port'] ?? '') ??
      int.tryParse(Platform.environment['PORT'] ?? '') ??
      8787;
  await server.start(port: port);
  stdout.writeln(
    'memory_server listening on http://${flags['host'] ?? '127.0.0.1'}:'
    '${server.port} (dir=$dir, embeddings=${embeddings != null ? 'on' : 'off'})',
  );
}

Map<String, String> _parseFlags(List<String> args) {
  final out = <String, String>{};
  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (!arg.startsWith('--')) continue;
    final key = arg.substring(2);
    if (i + 1 < args.length && !args[i + 1].startsWith('--')) {
      out[key] = args[++i];
    } else {
      out[key] = 'true';
    }
  }
  return out;
}
