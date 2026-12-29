/// HTTP client for the memory service (issue #9).
///
/// Web-safe: `package:http` + pure Dart (no `dart:io`), so the same client
/// runs in the CLI, an AOT binary, a Flutter app and the browser
/// (aiin.by web). Mirrors the local [KBMemoryStore] surface the harness
/// already uses: remember/preview/list/search/findById/updateRecord/
/// deleteRecord/deleteRecordByText/findDuplicate/mergeRecords.
library;

import 'dart:convert';

import 'package:http/http.dart' as http;

import '../search/memory_search.dart';
import '../server/memory_wire.dart';
import '../storage/kb_memory_record.dart';
import '../storage/memory_delete_result.dart';
import '../storage/memory_write_result.dart';
import 'memory_client_config.dart';

/// A non-2xx response from the memory service.
class MemoryHttpException implements Exception {
  const MemoryHttpException(this.statusCode, this.message);

  final int statusCode;
  final String message;

  bool get unauthorized => statusCode == 401;

  @override
  String toString() => 'MemoryHttpException($statusCode): $message';
}

/// Client for the memory HTTP service.
class MemoryHttpClient {
  MemoryHttpClient(
    this.baseUrl, {
    this.token,
    http.Client? httpClient,
    this.timeout = const Duration(seconds: 15),
  }) : _http = httpClient ?? http.Client();

  /// Builds a client from a parsed host config (issue #9 config contract).
  factory MemoryHttpClient.fromConfig(
    MemoryClientConfig config, {
    http.Client? httpClient,
  }) {
    final url = config.serverUrl;
    if (url == null || url.isEmpty) {
      throw ArgumentError('MemoryClientConfig has no server.url');
    }
    return MemoryHttpClient(
      Uri.parse(url),
      token: config.token,
      timeout: config.timeout,
      httpClient: httpClient,
    );
  }

  final Uri baseUrl;
  final String? token;
  final Duration timeout;
  final http.Client _http;

  // --- store surface -------------------------------------------------------

  Future<MemoryWriteResult> rememberNote(
    String text, {
    String author = 'agent',
    String? area,
    List<String>? topics,
    List<String>? tags,
    double importance = 0.5,
    bool sensitive = false,
  }) => _remember(
    'note',
    text,
    author: author,
    area: area,
    topics: topics,
    tags: tags,
    importance: importance,
    sensitive: sensitive,
  );

  Future<MemoryWriteResult> rememberAnswer(
    String text, {
    String author = 'agent',
    String? area,
    List<String>? topics,
    List<String>? tags,
    String? answersQuestion,
    double importance = 0.5,
    bool sensitive = false,
  }) => _remember(
    'answer',
    text,
    author: author,
    area: area,
    topics: topics,
    tags: tags,
    importance: importance,
    sensitive: sensitive,
    extra: {'answersQuestion': answersQuestion},
  );

  Future<MemoryWriteResult> rememberQuestion(
    String text, {
    String author = 'agent',
    String? area,
    List<String>? topics,
    List<String>? tags,
    String? answeredBy,
    double importance = 0.5,
    bool sensitive = false,
  }) => _remember(
    'question',
    text,
    author: author,
    area: area,
    topics: topics,
    tags: tags,
    importance: importance,
    sensitive: sensitive,
    extra: {'answeredBy': answeredBy},
  );

  Future<MemoryWriteResult> previewNote(
    String text, {
    String author = 'agent',
    String? area,
    List<String>? topics,
    List<String>? tags,
    double importance = 0.5,
    bool sensitive = false,
  }) async {
    final json = await _post('/v1/preview', {
      'text': text,
      'author': author,
      if (area != null) 'area': area,
      if (topics != null) 'topics': topics,
      if (tags != null) 'tags': tags,
      'importance': importance,
      'sensitive': sensitive,
    });
    return memoryWriteResultFromJson(json);
  }

  Future<List<MemoryRecord>> list({
    String? type,
    List<String>? tags,
    int? limit,
    bool? sensitive,
  }) async {
    final json = await _post('/v1/list', {
      if (type != null) 'type': type,
      if (tags != null) 'tags': tags,
      if (limit != null) 'limit': limit,
      if (sensitive != null) 'sensitive': sensitive,
    });
    final records = (json['records'] as List? ?? const []);
    return [
      for (final r in records)
        memoryRecordFromJson(Map<String, dynamic>.from(r as Map)),
    ];
  }

  Future<List<MemorySearchHit>> search(
    String query, {
    int limit = 20,
    String? type,
    List<String>? tags,
    bool includeSensitive = true,
    String? mode,
  }) async {
    final json = await _post('/v1/search', {
      'query': query,
      'limit': limit,
      if (type != null) 'type': type,
      if (tags != null) 'tags': tags,
      'includeSensitive': includeSensitive,
      if (mode != null) 'mode': mode,
    });
    final hits = (json['hits'] as List? ?? const []);
    return [
      for (final h in hits)
        memorySearchHitFromJson(Map<String, dynamic>.from(h as Map)),
    ];
  }

  Future<MemoryRecord?> findById(String id) async {
    try {
      final json = await _send('GET', '/v1/record/$id');
      final record = json['record'];
      if (record == null) return null;
      return memoryRecordFromJson(Map<String, dynamic>.from(record as Map));
    } on MemoryHttpException catch (e) {
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }

  Future<MemoryRecord> updateRecord(
    String id, {
    String? text,
    List<String>? tags,
    double? importance,
    bool? sensitive,
  }) async {
    final json = await _send('PATCH', '/v1/record/$id', {
      if (text != null) 'text': text,
      if (tags != null) 'tags': tags,
      if (importance != null) 'importance': importance,
      if (sensitive != null) 'sensitive': sensitive,
    });
    return memoryRecordFromJson(
      Map<String, dynamic>.from(json['record'] as Map),
    );
  }

  Future<bool> deleteRecord(String id) async {
    final json = await _send('DELETE', '/v1/record/$id');
    return json['deleted'] as bool? ?? false;
  }

  Future<MemoryDeleteResult> deleteRecordByText(String text) async {
    final json = await _post('/v1/delete-by-text', {'text': text});
    return memoryDeleteResultFromJson(json);
  }

  Future<MemoryRecord?> findDuplicate(String text) async {
    final json = await _post('/v1/find-duplicate', {'text': text});
    final record = json['record'];
    if (record == null) return null;
    return memoryRecordFromJson(Map<String, dynamic>.from(record as Map));
  }

  Future<MemoryRecord> mergeRecords(
    String keepId,
    List<String> dropIds, {
    bool mergeTags = true,
    bool mergeRelations = true,
    bool appendText = false,
  }) async {
    final json = await _post('/v1/merge', {
      'keepId': keepId,
      'dropIds': dropIds,
      'mergeTags': mergeTags,
      'mergeRelations': mergeRelations,
      'appendText': appendText,
    });
    return memoryRecordFromJson(
      Map<String, dynamic>.from(json['record'] as Map),
    );
  }

  /// Server capability/liveness payload.
  Future<Map<String, dynamic>> health() => _send('GET', '/v1/health');

  /// Server-side re-index pass (returns the report JSON).
  Future<Map<String, dynamic>> reindex({bool rebuild = false}) =>
      _post('/v1/reindex', {'rebuild': rebuild});

  void close() => _http.close();

  // --- plumbing ------------------------------------------------------------

  Future<MemoryWriteResult> _remember(
    String kind,
    String text, {
    required String author,
    required String? area,
    required List<String>? topics,
    required List<String>? tags,
    required double importance,
    required bool sensitive,
    Map<String, Object?> extra = const {},
  }) async {
    final json = await _post('/v1/remember', {
      'kind': kind,
      'text': text,
      'author': author,
      if (area != null) 'area': area,
      if (topics != null) 'topics': topics,
      if (tags != null) 'tags': tags,
      'importance': importance,
      'sensitive': sensitive,
      for (final e in extra.entries)
        if (e.value != null) e.key: e.value,
    });
    return memoryWriteResultFromJson(json);
  }

  Future<Map<String, dynamic>> _post(String path, Map<String, dynamic> body) =>
      _send('POST', path, body);

  Future<Map<String, dynamic>> _send(
    String method,
    String path, [
    Map<String, dynamic>? body,
  ]) async {
    final base = baseUrl.toString().replaceAll(RegExp(r'/+$'), '');
    final uri = Uri.parse('$base$path');
    final headers = {
      'content-type': 'application/json',
      if (token != null && token!.isNotEmpty) 'authorization': 'Bearer $token',
    };
    final response = await _call(
      method,
      uri,
      headers,
      jsonEncode(body ?? const {}),
    );
    final json = _decodeBody(response);
    if (response.statusCode >= 400) {
      throw MemoryHttpException(
        response.statusCode,
        '${json['error'] ?? 'HTTP ${response.statusCode}'}',
      );
    }
    return json;
  }

  Future<http.Response> _call(
    String method,
    Uri uri,
    Map<String, String> headers,
    String body,
  ) {
    final future = switch (method) {
      'GET' => _http.get(uri, headers: headers),
      'PATCH' => _http.patch(uri, headers: headers, body: body),
      'DELETE' => _http.delete(uri, headers: headers),
      _ => _http.post(uri, headers: headers, body: body),
    };
    return future.timeout(timeout);
  }

  Map<String, dynamic> _decodeBody(http.Response response) {
    final text = utf8.decode(response.bodyBytes);
    if (text.isEmpty) return <String, dynamic>{};
    try {
      return Map<String, dynamic>.from(jsonDecode(text) as Map);
    } on Object {
      return {'error': text};
    }
  }
}
