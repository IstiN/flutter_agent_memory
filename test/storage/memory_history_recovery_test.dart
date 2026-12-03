import 'dart:io';

import 'package:flutter_agent_memory/flutter_agent_memory.dart';
import 'package:test/test.dart';

import '../fake_llm_provider.dart';

/// The fixture note ids: (revised, plain, tombstoned).
typedef FixtureNotes = (String, String, String);

/// GOAL #2607 item 0.5 (AC9): recovery of legacy memory notes from git
/// history — original content (and dates) preserved, tombstones win,
/// duplicates skipped, every decision in the report (zero silent losses).
/// Runs against the real `git` binary with a fixture repo shaped like the
/// pre-gh-2185 harness store (`memory/note/`, `memory/deleted/`).
void main() {
  final gitAvailable = _gitAvailable();

  late Directory tmpDir;
  late Directory repoDir;

  setUp(() async {
    tmpDir = await Directory.systemTemp.createTemp('kb_recovery_');
    repoDir = Directory('${tmpDir.path}/repo');
    await repoDir.create(recursive: true);
  });

  tearDown(() async {
    if (tmpDir.existsSync()) await tmpDir.delete(recursive: true);
  });

  Future<void> git(List<String> args) async {
    final result = await Process.run(
      'git',
      ['-C', repoDir.path, ...args],
      environment: const {
        'GIT_AUTHOR_NAME': 'Test',
        'GIT_AUTHOR_EMAIL': 'test@example.com',
        'GIT_COMMITTER_NAME': 'Test',
        'GIT_COMMITTER_EMAIL': 'test@example.com',
      },
    );
    expect(result.exitCode, 0, reason: '$args → ${result.stderr}');
  }

  Future<void> commit(String message) async {
    await git(['add', '-A']);
    await git(['commit', '-q', '-m', message]);
  }

  /// Builds the legacy-layout history:
  /// - n_0001: added, then revised (latest blob must win);
  /// - n_0002: plain;
  /// - n_0003: tombstoned via a legacy `memory/deleted/<id>_<fp8>.md` file.
  /// Returns the deterministic note ids.
  /// Fixture note ids: (revised, plain, tombstoned).
  Future<FixtureNotes> buildFixture() async {
    await git(['init', '-q']);
    await git(['symbolic-ref', 'HEAD', 'refs/heads/main']);

    final notes = Directory('${repoDir.path}/memory/note');
    notes.createSync(recursive: true);
    void writeNote(String id, String text) {
      File('${notes.path}/$id.md').writeAsStringSync('''
---
id: "$id"
type: "note"
author: "agent"
date: "2026-08-16T21:12:15Z"
area: "project"
topics: []
importance: 0.7
level: 1
tags: ["legacy"]
---

# Note: $id

$text
''');
    }

    // Deterministic ids: allocate through a real store with the same texts.
    final seed = Directory.systemTemp.createTempSync('kb_recovery_seed_');
    addTearDown(() => seed.deleteSync(recursive: true));
    final seedStore = KBMemoryStore.file(
      seed.path,
      provider: FakeLlmProvider(const {}),
      source: 'test',
    );
    final note1 = (await seedStore.addNote(text: 'Surviving legacy fact.')).id;
    final note2 = (await seedStore.addNote(text: 'Another legacy fact.')).id;
    final note3 = (await seedStore.addNote(text: 'Tombstoned legacy fact.')).id;
    writeNote(note1, 'Surviving legacy fact.');
    writeNote(note2, 'Another legacy fact.');
    writeNote(note3, 'Tombstoned legacy fact.');
    await commit('base: legacy notes');

    // Revise note1 on top (latest blob must win).
    final f1 = File('${notes.path}/$note1.md');
    f1.writeAsStringSync(
      f1.readAsStringSync().replaceFirst(
        'Surviving legacy fact.',
        'Surviving legacy fact, revised.',
      ),
    );
    await commit('revise note1');

    // Tombstone note3 the legacy way.
    final fp = memoryTextFingerprint('Tombstoned legacy fact.');
    File('${repoDir.path}/memory/deleted/${note3}_${fp.substring(0, 8)}.md')
      ..parent.createSync(recursive: true)
      ..writeAsStringSync('''
---
id: $note3
fingerprint: $fp
type: note
---

Tombstoned legacy fact.
''');
    await commit('tombstone note3');
    return (note1, note2, note3);
  }

  KBMemoryStore newStore() => KBMemoryStore.file(
    '${tmpDir.path}/store',
    provider: FakeLlmProvider(const {}),
    source: 'test',
  );

  MemoryHistoryRecovery recovery(KbStorage storage) =>
      MemoryHistoryRecovery(storage, repoDir: repoDir.path);

  test(
    'restores latest blobs; tombstones skipped; store serves the notes',
    () async {
      final (note1, note2, note3) = await buildFixture();
      final store = newStore();
      final report = await recovery(store.storage).recover();

      expect(report.restored, hasLength(2));
      expect(report.restored.map((r) => r.id).toSet(), {note1, note2});
      // Latest blob wins: note1 has the revised text.
      final content = await store.storage.readEntity('note', note1);
      expect(content, contains('revised.'));
      // Original date preserved from the frontmatter.
      expect(content, contains('2026-08-16'));
      // The tombstoned note is in the skip report with the reason.
      final tombstoneSkip = report.skipped.singleWhere(
        (x) => x.reason == 'tombstoned',
      );
      expect(tombstoneSkip.id, note3);
      expect(await store.isDeleted(note3), isTrue);
      final records = await store.list();
      expect(records.map((r) => r.id), containsAll([note1, note2]));
      expect(report.summary(), contains('restored 2'));
    },
    skip: gitAvailable ? false : 'git binary not available',
  );

  test('dry run reports without writing', () async {
    final (note1, _, note3) = await buildFixture();
    final store = newStore();
    final report = await recovery(store.storage).recover(dryRun: true);
    expect(report.restored, hasLength(2));
    expect(report.restored.first.id, anyOf(note1, note3));
    expect(await store.list(), isEmpty);
    expect(await store.isDeleted(note3), isFalse);
  }, skip: gitAvailable ? false : 'git binary not available');

  test('idempotent: second run reports only skips', () async {
    final (_, _, note3) = await buildFixture();
    final store = newStore();
    await recovery(store.storage).recover();
    final second = await recovery(store.storage).recover();
    expect(second.restored, isEmpty);
    expect(second.skipsByReason['duplicate'], 2);
    expect(second.skipsByReason['tombstoned'], 1);
    expect(await store.isDeleted(note3), isTrue);
  }, skip: gitAvailable ? false : 'git binary not available');

  test(
    'a store-side tombstone (applied after a first recovery) also wins',
    () async {
      final (_, note2, _) = await buildFixture();
      final store = newStore();
      // First recovery imports the notes; the user then deletes one.
      await recovery(store.storage).recover();
      expect(await store.deleteRecord(note2), isTrue);
      // A later recovery pass (e.g. re-run after another clone's sync) must
      // not resurrect the deleted note: the store tombstone wins.
      final report = await recovery(store.storage).recover();
      expect(report.restored, isEmpty);
      final tombstoneSkips = report.skipped
          .where((x) => x.reason == 'tombstoned')
          .map((x) => x.id)
          .toSet();
      expect(tombstoneSkips, hasLength(2));
      expect(await store.isDeleted(note2), isTrue);
      expect(await store.list(), hasLength(1));
    },
    skip: gitAvailable ? false : 'git binary not available',
  );
}

bool _gitAvailable() {
  try {
    return Process.runSync('git', ['--version']).exitCode == 0;
  } catch (_) {
    return false;
  }
}
