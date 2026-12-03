import 'dart:io';

import 'package:flutter_agent_memory/flutter_agent_memory.dart';
import 'package:test/test.dart';

import '../fake_llm_provider.dart';

/// GOAL #2607 item 0 + AC12: the git file layer of the memory store —
/// content-addressed per-note files, no shared mutable indexes, tombstone
/// convergence in both directions.
void main() {
  late Directory tmpDir;

  setUp(() async {
    tmpDir = await Directory.systemTemp.createTemp('kb_mirror_');
  });

  tearDown(() async {
    if (tmpDir.existsSync()) await tmpDir.delete(recursive: true);
  });

  KBMemoryStore store({String? path}) => KBMemoryStore.file(
    path ?? tmpDir.path,
    provider: FakeLlmProvider(const {}),
    source: 'test',
  );

  List<String> treeFiles(Directory dir) {
    if (!dir.existsSync()) return const [];
    return dir
        .listSync(recursive: true)
        .whereType<File>()
        .map((f) => f.path.substring(dir.path.length + 1).replaceAll('\\', '/'))
        .toList()
      ..sort();
  }

  group('projectTo (store → git layer)', () {
    test(
      'live notes are content-addressed; deleted notes converge to tombstones',
      () async {
        final s = store();
        final keep = await s.addNote(text: 'Surviving note.');
        final gone = await s.addNote(text: 'Deleted note.');
        await s.deleteRecord(gone.id);

        final dir = Directory('${tmpDir.path}/git');
        final report = await MemoryFileMirror(s.storage).projectTo(dir);

        expect(report.writtenFiles, greaterThan(0));
        final fpKeep = memoryTextFingerprint('Surviving note.').substring(0, 8);
        expect(
          treeFiles(dir),
          contains(
            'notes/${keep.id}_${memoryTextFingerprint('Surviving note.').substring(0, 8)}.md',
          ),
        );
        // The deleted note's live file is gone; a tombstone file exists.
        expect(
          treeFiles(dir).where((f) => f.startsWith('notes/${gone.id}')),
          isEmpty,
        );
        expect(
          treeFiles(dir).any((f) => f.startsWith('deleted/${gone.id}')),
          isTrue,
        );
        expect(treeFiles(dir), contains('DELETIONS.md'));
        // Pure function: name helper matches what was written.
        expect(
          MemoryFileMirror.entityFileName(
            keep.id,
            memoryTextFingerprint('Surviving note.'),
          ),
          endsWith('$fpKeep.md'),
        );
      },
    );

    test('edit is a rename: new fingerprint file in, old file out', () async {
      final s = store();
      final note = await s.addNote(text: 'Original text.');
      final dir = Directory('${tmpDir.path}/git');
      final mirror = MemoryFileMirror(s.storage);
      await mirror.projectTo(dir);

      await s.updateRecord(note.id, text: 'Edited text.');
      await mirror.projectTo(dir);

      final files = treeFiles(
        dir,
      ).where((f) => f.startsWith('notes/')).toList();
      expect(files, hasLength(1));
      expect(
        files.single,
        'notes/${note.id}_${memoryTextFingerprint('Edited text.').substring(0, 8)}.md',
      );
      // Second pass is a no-op.
      final again = await mirror.projectTo(dir);
      expect(again.writtenFiles, 0);
      expect(again.removedFiles, 0);
    });
  });

  group('importFrom (git layer → store, boot path)', () {
    test(
      'notes and tombstones import; tombstone wins over live content',
      () async {
        // Prepare a store and a mirror.
        final s = store();
        final live = await s.addNote(text: 'Live note content.');
        final gone = await s.addNote(text: 'Tombstoned note.');
        await s.deleteRecord(gone.id);
        final dir = Directory('${tmpDir.path}/git');
        await MemoryFileMirror(s.storage).projectTo(dir);

        // A rogue live file for the tombstoned id (stale checkout) loses.
        File(
          '${dir.path}/notes/${gone.id}_${memoryTextFingerprint('Tombstoned note.').substring(0, 8)}.md',
        ).writeAsStringSync('stale live content');

        // Fresh store boots from the mirror.
        final fresh = store(path: '${tmpDir.path}/fresh');
        final report = await MemoryFileMirror(fresh.storage).importFrom(dir);

        expect(report.importedRecords, 1);
        expect(await fresh.isDeleted(gone.id), isTrue);
        expect(await fresh.hasDeletedText('Tombstoned note.'), isTrue);
        final records = await fresh.list();
        expect(records.map((r) => r.id), [live.id]);
        // The rogue live file was removed (convergence to tombstone).
        expect(
          treeFiles(dir)
              .where((f) => f.contains(gone.id))
              .where((f) => f.startsWith('notes/')),
          isEmpty,
        );
        // The ledger was rebuilt from the per-note tombstone file.
        expect(await fresh.storage.readFile('DELETIONS.md'), contains(gone.id));
      },
    );

    test('legacy bare and legacy deleted names map 1:1', () async {
      final dir = Directory('${tmpDir.path}/legacy');
      await Directory('${dir.path}/note').create(recursive: true);
      await Directory('${dir.path}/deleted').create(recursive: true);
      final fp = memoryTextFingerprint('Legacy deleted fact.');
      File('${dir.path}/note/n_0001.md').writeAsStringSync('''
---
id: "n_0001"
date: "2026-08-16T21:12:15Z"
---

# Note: n_0001

Legacy era note.
''');
      // Legacy deleted name: <id>_<fp8>.md with the full fingerprint inside.
      File(
        '${dir.path}/deleted/n_0002_${fp.substring(0, 8)}.md',
      ).writeAsStringSync('''
---
id: n_0002
fingerprint: $fp
type: note
---

Legacy deleted fact.
''');

      final fresh = store(path: '${tmpDir.path}/fresh');
      final report = await MemoryFileMirror(
        fresh.storage,
        entityDirs: MemoryFileMirror.singularEntityDirs,
      ).importFrom(dir);

      expect(report.importedRecords, 1);
      expect(report.importedTombstones, 1);
      expect(await fresh.isDeleted('n_0002'), isTrue);
      expect((await fresh.list()).single.id, 'n_0001');
    });

    test(
      'same content deleted under another id is tombstoned by fingerprint',
      () async {
        final s = store();
        final gone = await s.addNote(text: 'Doomed sentence.');
        await s.deleteRecord(gone.id);
        final fp = memoryTextFingerprint('Doomed sentence.');

        final dir = Directory('${tmpDir.path}/mixed');
        // The tombstone must arrive through the mirror (per-note file).
        await MemoryFileMirror(s.storage).projectTo(dir);
        // The same TEXT survived under a different id in a stale replica.
        File('${dir.path}/notes/n_9999_deadbeef.md').writeAsStringSync('''
---
id: "n_9999"
date: "2026-09-01T00:00:00Z"
---

# Note: n_9999

Doomed sentence.
''');

        final fresh = store(path: '${tmpDir.path}/fresh');
        final report = await MemoryFileMirror(fresh.storage).importFrom(dir);
        expect(report.skippedTombstoned, 1);
        expect(
          File('${dir.path}/notes/n_9999_deadbeef.md').existsSync(),
          isFalse,
        );
        expect(await fresh.hasDeletedText('Doomed sentence.'), isTrue);
        expect(fp, isNotEmpty);
      },
    );
  });

  group('AC12 — divergent edits converge to the hosted verdict', () {
    test('both merge orders produce the identical single-winner tree', () async {
      // Common base.
      final base = store();
      final note = await base.addNote(text: 'Shared base note.');
      final dirBase = Directory('${tmpDir.path}/base');
      await MemoryFileMirror(base.storage).projectTo(dirBase);

      // Workspace A edits the note to textA.
      final storeA = store(path: '${tmpDir.path}/wsA');
      await MemoryFileMirror(storeA.storage).importFrom(dirBase);
      await storeA.updateRecord(note.id, text: 'Edit from workspace A.');
      final dirA = Directory('${tmpDir.path}/treeA');
      await MemoryFileMirror(storeA.storage).projectTo(dirA);

      // Workspace B edits the same note to textB.
      final storeB = store(path: '${tmpDir.path}/wsB');
      await MemoryFileMirror(storeB.storage).importFrom(dirBase);
      await storeB.updateRecord(note.id, text: 'Edit from workspace B.');
      final dirB = Directory('${tmpDir.path}/treeB');
      await MemoryFileMirror(storeB.storage).projectTo(dirB);

      // The two divergent trees coexist when merged (different file names —
      // no conflict), exactly as two git branches would.
      final merged = Directory('${tmpDir.path}/merged');
      for (final src in [dirA, dirB]) {
        for (final f in treeFiles(src)) {
          final target = File('${merged.path}/$f');
          target.parent.createSync(recursive: true);
          f == 'DELETIONS.md'
              ? target.writeAsStringSync('---\nconsolidatedUpTo: 0\n---\n')
              : File('${src.path}/$f').copySync(target.path);
        }
      }
      expect(
        treeFiles(merged).where((f) => f.startsWith('notes/')),
        hasLength(2),
      );

      // The hosted layer's verdict: B's edit wins. Project the winner store
      // onto the merged tree in both orders — final trees are identical and
      // hold exactly one live file per id with the winner's fingerprint.
      final winnerStore = store(path: '${tmpDir.path}/winner');
      final winnerContent = await storeB.storage.readEntity('note', note.id);
      await winnerStore.storage.writeEntity('note', note.id, winnerContent!);
      final expectedName =
          'notes/${note.id}_${memoryTextFingerprint('Edit from workspace B.').substring(0, 8)}.md';

      final merged2 = Directory('${tmpDir.path}/merged2');
      for (final f in treeFiles(merged)) {
        final target = File('${merged2.path}/$f');
        target.parent.createSync(recursive: true);
        f == 'DELETIONS.md'
            ? target.writeAsStringSync('---\nconsolidatedUpTo: 0\n---\n')
            : File('${merged.path}/$f').copySync(target.path);
      }
      await MemoryFileMirror(winnerStore.storage).projectTo(merged);
      await MemoryFileMirror(winnerStore.storage).projectTo(merged2);

      final filesMerged = treeFiles(
        merged,
      ).where((f) => f.startsWith('notes/'));
      final filesMerged2 = treeFiles(
        merged2,
      ).where((f) => f.startsWith('notes/'));
      expect(filesMerged, [expectedName]);
      expect(filesMerged, filesMerged2);
      expect(treeFiles(merged), treeFiles(merged2));
    });
  });
}
