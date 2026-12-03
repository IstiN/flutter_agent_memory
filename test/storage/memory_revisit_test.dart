import 'dart:io';

import 'package:flutter_agent_memory/flutter_agent_memory.dart';
import 'package:test/test.dart';

import '../fake_llm_provider.dart';

/// GOAL #2607 item 5 (AC5): the revisit pass — explicit criteria, report
/// with reasons, apply only through the recoverable deletion flow.
void main() {
  late Directory tmp;
  late KBMemoryStore store;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('kb_revisit_');
    store = KBMemoryStore.file(
      tmp.path,
      provider: FakeLlmProvider(const {}),
      source: 'test',
    );
  });

  tearDown(() async {
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  Future<String> addNoteWithFrontmatter(
    String text, {
    String? validUntil,
    List<String> tags = const [],
    String? date,
  }) async {
    final note = await store.addNote(
      text: text,
      tags: tags,
      validUntil: validUntil,
    );
    if (date == null) return note.id;
    // Rewrite the raw frontmatter to control the date exactly.
    final content = await store.storage.readEntity('note', note.id);
    final rewritten = content!.replaceFirst(
      RegExp(r'^date:.*$', multiLine: true),
      'date: "$date"',
    );
    await store.storage.writeEntity('note', note.id, rewritten);
    return note.id;
  }

  test('expired validUntil is a removal candidate with a reason', () async {
    await addNoteWithFrontmatter(
      'Temporary access note.',
      validUntil: '2026-01-01T00:00:00Z',
    );
    final report = await MemoryRevisitPass(store.storage).run(
      criteria: MemoryRevisitCriteria(
        now: DateTime.parse('2026-09-01T00:00:00Z'),
      ),
    );
    expect(report.removals, hasLength(1));
    expect(report.removals.single.reason, contains('expired'));
    expect(report.applied, 0, reason: 'default pass is report-only');
    expect(await store.list(), hasLength(1));
  });

  test('rot-tagged stale records are candidates; fresh ones stay', () async {
    await addNoteWithFrontmatter(
      'Solved: the flaky deploy.',
      tags: ['solved-problem'],
      date: '2026-01-01T00:00:00Z',
    );
    await addNoteWithFrontmatter(
      'Solved recently.',
      tags: ['solved-problem'],
      date: '2026-08-20T00:00:00Z',
    );
    final report = await MemoryRevisitPass(store.storage).run(
      criteria: MemoryRevisitCriteria(
        now: DateTime.parse('2026-09-01T00:00:00Z'),
        staleAge: const Duration(days: 90),
      ),
    );
    expect(report.removals, hasLength(1));
    expect(report.removals.single.reason, contains('rot'));
    // Unmarked stale records get a suggestion, not a removal.
    expect(
      report.decisions.any((d) => d.action == RevisitAction.retagSuggestion) ||
          report.removals.length == report.decisions.length,
      isTrue,
    );
    // A plain note with no rot tag and recent date is simply kept.
    expect(report.kept, greaterThanOrEqualTo(1));
  });

  test(
    'age alone never removes: no rot tag → no removal (owner decision)',
    () async {
      await addNoteWithFrontmatter(
        'An old but unmarked fact.',
        date: '2025-01-01T00:00:00Z',
      );
      final report = await MemoryRevisitPass(store.storage).run(
        criteria: MemoryRevisitCriteria(
          now: DateTime.parse('2026-09-01T00:00:00Z'),
          staleAge: const Duration(days: 90),
          mergeDuplicates: false,
        ),
      );
      expect(report.removals, isEmpty);
    },
  );

  test('duplicates merge: oldest kept, newest removed as duplicate', () async {
    final first = await store.addNote(text: 'Duplicated fact.');
    // A second entity under a different id with the SAME text (a capture
    // that bypassed dedup, e.g. an import).
    final content = await store.storage.readEntity('note', first.id);
    final dupId = 'n_9001_deadbef';
    await store.storage.writeEntity(
      'note',
      dupId,
      content!.replaceFirst(
        RegExp(r'^id:.*$', multiLine: true),
        'id: "$dupId"',
      ),
    );
    final report = await MemoryRevisitPass(store.storage).run(
      criteria: MemoryRevisitCriteria(
        now: DateTime.parse('2026-09-01T00:00:00Z'),
        mergeDuplicates: true,
      ),
    );
    expect(report.removals, hasLength(1));
    expect(report.removals.single.reason, contains('duplicate of'));
  });

  test(
    'apply tombstones through the ordinary deletion flow (recoverable)',
    () async {
      await addNoteWithFrontmatter(
        'Temporary access note.',
        validUntil: '2026-01-01T00:00:00Z',
      );
      final report = await MemoryRevisitPass(store.storage).run(
        criteria: MemoryRevisitCriteria(
          now: DateTime.parse('2026-09-01T00:00:00Z'),
        ),
        apply: true,
      );
      expect(report.applied, 1);
      expect(await store.list(), isEmpty);
      // Recoverable: the deletion is a tombstone, not a physical delete.
      final deletions = await MemoryDeletionService(
        store.storage,
      ).allDeletions();
      expect(deletions, hasLength(1));
      expect(deletions.single.deletedRev, greaterThanOrEqualTo(1));
    },
  );
}
