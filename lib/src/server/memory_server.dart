/// HTTP memory service (issue #9): serves the [KBMemoryStore] surface over
/// a JSON REST API, so the CLI / apps / browsers use the same memory tools
/// while the files live on the server.
///
/// Browser-friendly: every response carries CORS headers and `OPTIONS`
/// preflight is answered. Auth: bearer token (`Authorization: Bearer …`);
/// fail-closed unless `allowAnonymous` is set explicitly.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../search/memory_aliases.dart';
import '../search/memory_embedding_index.dart';
import '../search/memory_hybrid_search.dart';
import '../search/memory_search.dart';
import '../storage/kb_memory_store.dart';
import '../storage/memory_capabilities.dart';
import 'memory_wire.dart';

/// The memory HTTP service.
class MemoryServer {
  MemoryServer(
    this.store, {
    this.token,
    this.allowAnonymous = false,
    this.embeddings,
    this.aliases = const MemoryAliases(),
    this.allowedOrigins = const ['*'],
  }) {
    if ((token == null || token!.isEmpty) && !allowAnonymous) {
      throw ArgumentError(
        'MemoryServer requires a bearer token (pass token: … or '
        'allowAnonymous: true explicitly)',
      );
    }
  }

  final KBMemoryStore store;
  final String? token;
  final bool allowAnonymous;

  /// Optional server-side embedding index (hybrid search /reindex).
  final MemoryEmbeddingIndex? embeddings;
  final MemoryAliases aliases;

  /// `Access-Control-Allow-Origin` values; `['*']` by default.
  final List<String> allowedOrigins;

  HttpServer? _server;

  /// The bound port (0 before [start]).
  int get port => _server?.port ?? 0;

  /// Base URL clients use, e.g. `http://127.0.0.1:8788`.
  Uri get baseUrl => Uri(scheme: 'http', host: '127.0.0.1', port: port);

  Future<void> start({int port = 0, InternetAddress? address}) async {
    final server = await HttpServer.bind(
      address ?? InternetAddress.loopbackIPv4,
      port,
    );
    _server = server;
    server.listen((request) => unawaited(_handle(request)));
  }

  Future<void> stop() async {
    await _server?.close(force: true);
    _server = null;
  }

  // --- routing -------------------------------------------------------------

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    _cors(response);
    try {
      if (request.method == 'OPTIONS') {
        response.statusCode = HttpStatus.noContent;
        await response.close();
        return;
      }
      final path = request.uri.path;
      if (path == '/v1/health' && request.method == 'GET') {
        await _json(response, {
          'ok': true,
          'version': MemoryCapabilities.version,
          'capabilities': memoryCapabilitiesToJson(),
          'embeddings': {
            'enabled': embeddings != null,
            'provider': embeddings?.provider.id,
            'indexed': embeddings?.indexedIds().length ?? 0,
          },
        });
        return;
      }
      if (!_authorized(request)) {
        await _json(response, {
          'error': 'unauthorized',
        }, status: HttpStatus.unauthorized);
        return;
      }
      await _route(request, response, path);
    } on _HttpError catch (e) {
      await _json(response, {'error': e.message}, status: e.status);
    } on Object catch (e) {
      await _json(response, {
        'error': e.toString(),
      }, status: HttpStatus.internalServerError);
    }
  }

  bool _authorized(HttpRequest request) {
    if (allowAnonymous) return true;
    final header = request.headers.value(HttpHeaders.authorizationHeader);
    return header != null && header == 'Bearer $token';
  }

  Future<void> _route(
    HttpRequest request,
    HttpResponse response,
    String path,
  ) async {
    if (request.method == 'POST') {
      final handler = _postRoutes[path];
      if (handler != null) return handler(request, response);
    }
    if (path.startsWith('/v1/record/')) {
      final id = Uri.decodeComponent(path.substring('/v1/record/'.length));
      return _recordRoute(request, response, request.method, id);
    }
    throw _HttpError(
      HttpStatus.notFound,
      'no route for ${request.method} $path',
    );
  }

  Map<String, Future<void> Function(HttpRequest, HttpResponse)>
  get _postRoutes => {
    '/v1/remember': _remember,
    '/v1/preview': _preview,
    '/v1/list': _list,
    '/v1/search': _search,
    '/v1/find-duplicate': _findDuplicate,
    '/v1/merge': _merge,
    '/v1/delete-by-text': _deleteByText,
    '/v1/reindex': _reindex,
  };

  Future<void> _preview(HttpRequest request, HttpResponse response) async {
    final body = await _body(request);
    final result = await store.previewNote(
      _str(body, 'text'),
      author: _optStr(body, 'author') ?? 'agent',
      area: _optStr(body, 'area'),
      topics: _strList(body, 'topics'),
      tags: _strList(body, 'tags'),
      importance: _double(body, 'importance') ?? 0.5,
      sensitive: body['sensitive'] as bool? ?? false,
    );
    await _json(response, memoryWriteResultToJson(result));
  }

  Future<void> _list(HttpRequest request, HttpResponse response) async {
    final body = await _body(request);
    final records = await store.list(
      type: _optStr(body, 'type'),
      tags: _strList(body, 'tags'),
      limit: _int(body, 'limit'),
      sensitive: body['sensitive'] as bool?,
    );
    await _json(response, {
      'records': [for (final r in records) memoryRecordToJson(r)],
    });
  }

  Future<void> _findDuplicate(
    HttpRequest request,
    HttpResponse response,
  ) async {
    final body = await _body(request);
    final record = await store.findDuplicate(_str(body, 'text'));
    await _json(response, {
      'record': record == null ? null : memoryRecordToJson(record),
    });
  }

  Future<void> _merge(HttpRequest request, HttpResponse response) async {
    final body = await _body(request);
    final record = await store.mergeRecords(
      _str(body, 'keepId'),
      _strList(body, 'dropIds') ?? const [],
      mergeTags: body['mergeTags'] as bool? ?? true,
      mergeRelations: body['mergeRelations'] as bool? ?? true,
      appendText: body['appendText'] as bool? ?? false,
    );
    await _json(response, {'record': memoryRecordToJson(record)});
  }

  Future<void> _deleteByText(HttpRequest request, HttpResponse response) async {
    final body = await _body(request);
    final result = await store.deleteRecordByText(_str(body, 'text'));
    await _json(response, {'deletedIds': result.deletedIds});
  }

  Future<void> _reindex(HttpRequest request, HttpResponse response) async {
    final index = embeddings;
    if (index == null) {
      throw const _HttpError(
        HttpStatus.conflict,
        'embeddings are not configured on this server',
      );
    }
    final body = await _body(request);
    final report = await index.indexAll(
      rebuild: body['rebuild'] as bool? ?? false,
    );
    await _json(response, {
      'total': report.total,
      'embedded': report.embedded,
      'skipped': report.skipped,
      'elapsedMs': report.elapsed.inMilliseconds,
      'msPerNote': report.msPerNote,
    });
  }

  Future<void> _remember(HttpRequest request, HttpResponse response) async {
    final body = await _body(request);
    final kind = _optStr(body, 'kind') ?? 'note';
    final text = _str(body, 'text');
    final author = _optStr(body, 'author') ?? 'agent';
    final area = _optStr(body, 'area');
    final topics = _strList(body, 'topics');
    final tags = _strList(body, 'tags');
    final importance = _double(body, 'importance') ?? 0.5;
    final sensitive = body['sensitive'] as bool? ?? false;
    final result = switch (kind) {
      'note' => await store.rememberNote(
        text,
        author: author,
        area: area,
        topics: topics,
        tags: tags,
        importance: importance,
        sensitive: sensitive,
      ),
      'answer' => await store.rememberAnswer(
        text,
        author: author,
        area: area,
        topics: topics,
        tags: tags,
        answersQuestion: _optStr(body, 'answersQuestion'),
        importance: importance,
        sensitive: sensitive,
      ),
      'question' => await store.rememberQuestion(
        text,
        author: author,
        area: area,
        topics: topics,
        tags: tags,
        answeredBy: _optStr(body, 'answeredBy'),
        importance: importance,
        sensitive: sensitive,
      ),
      _ => throw _HttpError(
        HttpStatus.badRequest,
        'unknown kind: $kind (note|answer|question)',
      ),
    };
    await _json(response, memoryWriteResultToJson(result));
  }

  Future<void> _search(HttpRequest request, HttpResponse response) async {
    final body = await _body(request);
    final query = _str(body, 'query');
    final limit = _int(body, 'limit') ?? 20;
    final type = _optStr(body, 'type');
    final tags = _strList(body, 'tags');
    final includeSensitive = body['includeSensitive'] as bool? ?? true;
    final index = embeddings;
    final mode =
        _optStr(body, 'mode') ?? (index == null ? 'lexical' : 'hybrid');
    final useHybrid = index != null && mode != 'lexical' && mode != 'none';
    final hits = useHybrid
        ? await MemoryHybridSearch(
            store,
            index: index,
            aliases: aliases,
          ).search(
            query,
            limit: limit,
            type: type,
            tags: tags,
            includeSensitive: includeSensitive,
          )
        : await MemorySearch(store, aliases: aliases).search(
            query,
            limit: limit,
            type: type,
            tags: tags,
            includeSensitive: includeSensitive,
          );
    await _json(response, {
      'mode': useHybrid ? 'hybrid' : 'lexical',
      'hits': [for (final h in hits) memorySearchHitToJson(h)],
    });
  }

  Future<void> _recordRoute(
    HttpRequest request,
    HttpResponse response,
    String method,
    String id,
  ) async {
    switch (method) {
      case 'GET':
        final record = await store.findById(id);
        if (record == null) {
          throw _HttpError(HttpStatus.notFound, 'no record: $id');
        }
        await _json(response, {'record': memoryRecordToJson(record)});
        return;
      case 'PATCH':
        final body = await _body(request);
        final record = await store.updateRecord(
          id,
          text: _optStr(body, 'text'),
          tags: _strList(body, 'tags'),
          importance: _double(body, 'importance'),
          sensitive: body['sensitive'] as bool?,
        );
        await _json(response, {'record': memoryRecordToJson(record)});
        return;
      case 'DELETE':
        final deleted = await store.deleteRecord(id);
        await _json(response, {'deleted': deleted});
        return;
      default:
        throw _HttpError(
          HttpStatus.methodNotAllowed,
          'method $method not allowed on /v1/record/$id',
        );
    }
  }

  // --- plumbing ------------------------------------------------------------

  void _cors(HttpResponse response) {
    final origin = allowedOrigins.contains('*')
        ? '*'
        : allowedOrigins.join(', ');
    response.headers.set('Access-Control-Allow-Origin', origin);
    response.headers.set(
      'Access-Control-Allow-Headers',
      'authorization, content-type',
    );
    response.headers.set(
      'Access-Control-Allow-Methods',
      'GET, POST, PATCH, DELETE, OPTIONS',
    );
  }

  Future<Map<String, dynamic>> _body(HttpRequest request) async {
    final text = await utf8.decodeStream(request);
    if (text.trim().isEmpty) return <String, dynamic>{};
    final decoded = jsonDecode(text);
    if (decoded is! Map) {
      throw const _HttpError(HttpStatus.badRequest, 'body must be JSON object');
    }
    return Map<String, dynamic>.from(decoded);
  }

  Future<void> _json(
    HttpResponse response,
    Object payload, {
    int status = HttpStatus.ok,
  }) async {
    response.statusCode = status;
    response.headers.contentType = ContentType.json;
    response.write(jsonEncode(payload));
    await response.close();
  }

  static String _str(Map<String, dynamic> body, String key) {
    final value = body[key];
    if (value is! String || value.isEmpty) {
      throw _HttpError(HttpStatus.badRequest, 'missing field: $key');
    }
    return value;
  }

  static String? _optStr(Map<String, dynamic> body, String key) {
    final value = body[key];
    return value is String ? value : null;
  }

  static List<String>? _strList(Map<String, dynamic> body, String key) {
    final value = body[key];
    if (value == null) return null;
    if (value is! List) return null;
    return [for (final v in value) v.toString()];
  }

  static int? _int(Map<String, dynamic> body, String key) =>
      (body[key] as num?)?.toInt();

  static double? _double(Map<String, dynamic> body, String key) =>
      (body[key] as num?)?.toDouble();
}

class _HttpError implements Exception {
  const _HttpError(this.status, this.message);

  final int status;
  final String message;
}

/// Re-exported for the client error path.
typedef MemoryHttpError = _HttpError;

/// 401 helper used by clients to surface auth problems.
bool isMemoryUnauthorized(int status) => status == HttpStatus.unauthorized;
