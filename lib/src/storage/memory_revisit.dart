/// GOAL #2607 item 5 (AC5): the revisit pass — a one-shot maintenance run
/// that finds records worth removing (stale facts, expired facts,
/// duplicates) and, with `apply: true`, tombstones them via the ordinary
/// deletion flow (recoverable, ledgered — never a physical delete).
/// Every decision lands in [MemoryRevisitReport.decisions] with a reason:
/// the removal report.
///
/// Retention semantics (owner decision): no automatic expiry by age alone
/// — a record is a candidate only when it matches an explicit criterion
/// (expired `validUntil`, a rot tag, or an exact duplicate). Nothing is
/// deleted unless `apply` is set; the default pass is report-only.
library;

import '../utils/memory_utils.dart';
import 'kb_file_parser.dart';
import 'kb_storage.dart';
import 'memory_deletion_service.dart';

/// The revisit criteria — all explicit, no hidden defaults.
class MemoryRevisitCriteria {
  final DateTime now;

  /// Age past which a ROT-TAGGED record becomes a removal candidate.
  /// Records without a rot tag are never removed by age (owner decision:
  /// no automatic expiry by age alone).
  final Duration staleAge;

  /// Tags that mark a fact as rotted.
  final Set<String> rotTags;

  /// Decide duplicate removals (same normalized text under two ids).
  final bool mergeDuplicates;

  const MemoryRevisitCriteria({
    required this.now,
    this.staleAge = const Duration(days: 90),
    this.rotTags = MemoryRevisitPass.defaultRotTags,
    this.mergeDuplicates = true,
  });
}

/// What the revisit pass wants to do with a record.
enum RevisitAction { delete, retagSuggestion }

/// One revisit decision with its reason (the removal report line).
class RevisitDecision {
  final String id;
  final String type;
  final RevisitAction action;
  final String reason;

  /// Set when the pass ran with apply: whether the deletion landed.
  bool applied = false;

  RevisitDecision({
    required this.id,
    required this.type,
    required this.action,
    required this.reason,
  });

  bool get deletes => action == RevisitAction.delete;

  Map<String, Object?> toJson() => {
    'id': id,
    'type': type,
    'action': action.name,
    'reason': reason,
    'applied': applied,
  };

  @override
  String toString() =>
      '${deletes ? (applied ? "- $id" : "- $id (dry)") : "~ $id"}: $reason';
}

/// The removal report (AC5): every decision, counts, nothing silent.
class MemoryRevisitReport {
  final List<RevisitDecision> decisions = [];
  int kept = 0;
  int applied = 0;

  List<RevisitDecision> get removals =>
      decisions.where((d) => d.deletes).toList();

  Map<String, Object?> toJson() => {
    'kept': kept,
    'removals': removals.map((d) => d.toJson()).toList(),
    'suggestions': decisions
        .where((d) => d.action == RevisitAction.retagSuggestion)
        .map((d) => d.toJson())
        .toList(),
    'applied': applied,
  };

  String summary() =>
      'revisit: kept $kept, removals ${removals.length} '
      '(applied $applied), suggestions '
      '${decisions.length - removals.length}';

  @override
  String toString() =>
      '$summary\n${decisions.map((d) => d.toString()).join('\n')}';
}

/// The revisit pass itself.
class MemoryRevisitPass {
  MemoryRevisitPass(this.storage, {MemoryDeletionService? deletions})
    : deletions = deletions ?? MemoryDeletionService(storage);

  final KbStorage storage;
  final MemoryDeletionService deletions;
  final KBFileParser _parser = KBFileParser();

  /// Default rot tags: facts marked as solved/superseded must rot once
  /// they age past [MemoryRevisitCriteria.staleAge].
  static const Set<String> defaultRotTags = {
    'solved-problem',
    'obsolete',
    'superseded',
  };

  /// Criteria used when [run] gets none: today, default staleAge.
  static MemoryRevisitCriteria defaultCriteria() =>
      MemoryRevisitCriteria(now: DateTime.now().toUtc());

  /// Runs the pass. `apply: false` (default) reports only; true also
  /// tombstones via [MemoryDeletionService].
  Future<MemoryRevisitReport> run({
    MemoryRevisitCriteria? criteria,
    bool apply = false,
  }) async {
    final effective = criteria ?? defaultCriteria();
    final report = MemoryRevisitReport();
    void remove(String id, String type, String reason) => report.decisions.add(
      RevisitDecision(
        id: id,
        type: type,
        action: RevisitAction.delete,
        reason: reason,
      ),
    );
    final fingerprints = <String, String>{}; // fp -> kept id

    // Snapshot all records, then sort oldest first so duplicate
    // decisions are deterministic regardless of iteration order.
    final records = (await listEntityBlobs(
      storage,
    )).map((b) => (id: b.id, type: b.type, content: b.content)).toList();
    String dateOf(record) => frontmatterField(record.content, 'date') ?? '';
    records.sort((a, b) => dateOf(a).compareTo(dateOf(b)));

    for (final record in records) {
      final id = record.id;
      final type = record.type;
      final content = record.content;

      // 1. Expired fact: validUntil in the past (explicit criterion).
      final validUntil = frontmatterField(content, 'validUntil');
      if (validUntil != null &&
          DateTime.tryParse(validUntil) != null &&
          DateTime.parse(validUntil).isBefore(effective.now)) {
        remove(id, type, 'expired: validUntil $validUntil < ${effective.now}');
        continue;
      }

      // 2. Exact duplicate: same normalized text under another id — keep
      //    the oldest, remove the rest.
      if (effective.mergeDuplicates) {
        final text = _parser.entityText(type, content);
        if (text == null) continue;
        final fp = memoryTextFingerprint(text);
        final keptId = fingerprints[fp];
        if (keptId != null) {
          remove(id, type, 'duplicate of $keptId (same normalized text)');
          continue;
        }
        fingerprints[fp] = id;
      }

      // 3. Rot: a rot tag present AND the record older than staleAge.
      final date = DateTime.tryParse(frontmatterField(content, 'date') ?? '');
      if (date != null && effective.now.difference(date) > effective.staleAge) {
        final tags = content
            .toLowerCase()
            .replaceAll(RegExp(r'[#"\[\]]'), ' ')
            .split(RegExp(r'[\s,]'))
            .toSet();
        final rotTag = effective.rotTags
            .map((t) => t.toLowerCase())
            .where(tags.contains)
            .toList();
        if (rotTag.isNotEmpty) {
          remove(
            id,
            type,
            'rot: tagged ${rotTag.join(',')} and older than '
            '${effective.staleAge.inDays}d',
          );
          continue;
        }
        // Stale but not marked: suggest a retag instead of a delete.
        report.decisions.add(
          RevisitDecision(
            id: id,
            type: type,
            action: RevisitAction.retagSuggestion,
            reason:
                'stale (${effective.now.difference(date).inDays}d old) — '
                'consider a rot tag or a freshening update',
          ),
        );
      }
    }

    report.kept =
        records.length - report.decisions.where((d) => d.deletes).length;

    if (apply) {
      for (final d in report.decisions.where((d) => d.deletes)) {
        final result = await deletions.deleteById(d.id);
        d.applied = result.deleted;
        if (result.deleted) report.applied++;
      }
    }
    return report;
  }
}
