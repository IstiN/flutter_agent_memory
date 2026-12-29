/// JSON codecs shared by the memory HTTP service and its client
/// (issue #9). Pure Dart: no `dart:io`, so the client side compiles for
/// the browser too.
library;

import '../models/answer.dart';
import '../models/note.dart';
import '../models/question.dart';
import '../search/memory_search.dart';
import '../storage/kb_memory_record.dart';
import '../storage/memory_capabilities.dart';
import '../storage/memory_delete_result.dart';
import '../storage/memory_write_result.dart';

/// Encodes a [MemoryRecord] for the wire: the canonical entity JSON plus
/// the record-level view fields.
Map<String, dynamic> memoryRecordToJson(MemoryRecord record) {
  final entityType = record.entityType;
  final data = switch (entityType) {
    'note' => record.note!.toJson(),
    'question' => record.question!.toJson(),
    'answer' => record.answer!.toJson(),
    _ => <String, dynamic>{},
  };
  return {
    'entityType': entityType,
    'sensitive': record.sensitive,
    'accessCount': record.accessCount,
    'lastAccessedAt': record.lastAccessedAt,
    'importance': record.importance,
    'record': data,
  };
}

/// Rebuilds a [MemoryRecord] from [memoryRecordToJson].
MemoryRecord memoryRecordFromJson(Map<String, dynamic> json) {
  final entityType = json['entityType'] as String? ?? 'note';
  final data = Map<String, dynamic>.from(
    (json['record'] as Map?) ?? const <String, dynamic>{},
  );
  final sensitive = json['sensitive'] as bool? ?? false;
  switch (entityType) {
    case 'note':
      final note = Note.fromJson(data);
      return MemoryRecord(
        entityType: 'note',
        path: 'note/${note.id}',
        note: note,
        accessCount: note.accessCount,
        lastAccessedAt: note.lastAccessedAt,
        importance: note.importance,
        sensitive: sensitive,
      );
    case 'question':
      final question = Question.fromJson(data);
      return MemoryRecord(
        entityType: 'question',
        path: 'question/${question.id}',
        question: question,
        accessCount: question.accessCount,
        lastAccessedAt: question.lastAccessedAt,
        importance: question.importance,
        sensitive: sensitive,
      );
    case 'answer':
      final answer = Answer.fromJson(data);
      return MemoryRecord(
        entityType: 'answer',
        path: 'answer/${answer.id}',
        answer: answer,
        accessCount: answer.accessCount,
        lastAccessedAt: answer.lastAccessedAt,
        importance: answer.importance,
        sensitive: sensitive,
      );
    default:
      throw FormatException('Unknown entityType: $entityType');
  }
}

Map<String, dynamic> memoryWriteResultToJson(MemoryWriteResult result) => {
  'record': memoryRecordToJson(result.record),
  'created': result.created,
  'matchedBy': result.matchedBy,
};

MemoryWriteResult memoryWriteResultFromJson(Map<String, dynamic> json) {
  return MemoryWriteResult(
    record: memoryRecordFromJson(
      Map<String, dynamic>.from(json['record'] as Map),
    ),
    created: json['created'] as bool? ?? false,
    matchedBy: json['matchedBy'] as String?,
  );
}

Map<String, dynamic> memorySearchHitToJson(MemorySearchHit hit) => {
  'record': memoryRecordToJson(hit.record),
  'score': hit.score,
  'kind': hit.kind.name,
};

MemorySearchHit memorySearchHitFromJson(Map<String, dynamic> json) {
  final kindName = json['kind'] as String? ?? MemoryMatchKind.bm25.name;
  final kind = MemoryMatchKind.values.firstWhere(
    (k) => k.name == kindName,
    orElse: () => MemoryMatchKind.bm25,
  );
  return MemorySearchHit(
    record: memoryRecordFromJson(
      Map<String, dynamic>.from(json['record'] as Map),
    ),
    score: (json['score'] as num?)?.toDouble() ?? 0,
    kind: kind,
  );
}

Map<String, dynamic> memoryCapabilitiesToJson() => {
  'version': MemoryCapabilities.version,
  'writeResults': MemoryCapabilities.writeResults,
  'sensitive': MemoryCapabilities.sensitive,
  'preview': MemoryCapabilities.preview,
  'merge': MemoryCapabilities.merge,
  'findDuplicate': MemoryCapabilities.findDuplicate,
  'search': MemoryCapabilities.search,
  'aliases': MemoryCapabilities.aliases,
};

/// Deletion result JSON helper (server + client use the same shape).
Map<String, dynamic> memoryDeleteResultToJson(MemoryDeleteResult result) => {
  'deletedIds': result.deletedIds,
};

MemoryDeleteResult memoryDeleteResultFromJson(Map<String, dynamic> json) =>
    MemoryDeleteResult([
      for (final id in (json['deletedIds'] as List? ?? const [])) '$id',
    ]);
