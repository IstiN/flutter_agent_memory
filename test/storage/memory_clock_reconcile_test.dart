import 'dart:io';

import 'package:flutter_agent_memory/flutter_agent_memory.dart';
import 'package:test/test.dart';

import '../fake_llm_provider.dart';

/// GOAL #2607 items 1-2: the Lamport clock and the pure reconcile core.
void main() {
  group('MemoryClock', () {
    late Directory tmp;
    late KbStorage storage;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('kb_clock_');
      storage = KBMemoryStore.file(
        tmp.path,
        provider: FakeLlmProvider(const {}),
        source: 'test',
      ).storage;
    });

    tearDown(() async {
      if (tmp.existsSync()) await tmp.delete(recursive: true);
    });

    test('ticks monotonically and persists the counter', () async {
      final clock = MemoryClock(storage);
      expect(await clock.now(), 0);
      expect(await clock.tick(), 1);
      expect(await clock.tick(), 2);
      // A fresh instance reads the persisted counter.
      expect(await MemoryClock(storage).now(), 2);
    });

    test(
      'observe takes the max (E7: no wall clocks, only logical order)',
      () async {
        final clock = MemoryClock(storage);
        await clock.tick();
        await clock.tick();
        // A remote clock at 10 jumps the counter; an old value 3 changes nothing.
        expect(await clock.observe(10), 10);
        expect(await clock.observe(3), 10);
        expect(await clock.tick(), 11);
      },
    );

    test(
      'revOf reads the rev field; absent means 0 (legacy records)',
      () async {
        expect(MemoryClock.revOf('---\nrev: 7\ntype: note\n---\n\nbody'), 7);
        expect(
          MemoryClock.revOf('---\nid: "n_0001"\ntype: "note"\n---\n\nbody'),
          0,
        );
        expect(MemoryClock.revOf('no frontmatter'), 0);
      },
    );

    test('withRev replaces an existing line or inserts after ---', () async {
      final replaced = MemoryClock.withRev('---\nrev: 3\n---\n\nx', 9);
      expect(replaced, contains('rev: 9'));
      expect(replaced, isNot(contains('rev: 3')));
      final inserted = MemoryClock.withRev('---\nid: x\n---\n\nx', 4);
      expect(inserted.startsWith('---\nrev: 4\n'), isTrue);
      final prepended = MemoryClock.withRev('plain', 2);
      expect(prepended, startsWith('---\nrev: 2\n---\n'));
    });

    test(
      'store writes stamp rev (item 1: every write is a new revision)',
      () async {
        final store = KBMemoryStore.file(
          tmp.path,
          provider: FakeLlmProvider(const {}),
          source: 'test',
        );
        final note = await store.addNote(text: 'Revised truth.');
        final content = await store.storage.readEntity('note', note.id);
        expect(MemoryClock.revOf(content!), greaterThanOrEqualTo(1));
        // Editing ticks again: the rev grows.
        final updated = await store.updateRecord(
          note.id,
          text: 'Revised truth, again.',
        );
        final after = await store.storage.readEntity('note', note.id);
        expect(
          MemoryClock.revOf(after!),
          greaterThan(MemoryClock.revOf(content)),
        );
        expect(updated.id, note.id);
      },
    );
  });

  group('MemoryReconcile (pure, injected values)', () {
    ReconcileRecord rec(String id, int rev, String fp, [String content = '']) =>
        ReconcileRecord(
          id: id,
          type: 'note',
          rev: rev,
          fingerprint: fp,
          content: content,
        );

    MemoryDeletion tomb(String id, String fp, int deletedRev) => MemoryDeletion(
      seq: 1,
      id: id,
      type: 'note',
      fingerprint: fp,
      deletedAt: '',
      text: '',
      deletedRev: deletedRev,
    );

    test('AC3: a stale add (rev <= deletedRev) never resurrects', () {
      final result = MemoryReconcile.reconcile(
        local: const [],
        remote: [rec('n_0001', 5, 'fp_dead')],
        localTombstones: const [],
        remoteTombstones: [tomb('n_0001', 'fp_dead', 7)],
      );
      expect(result.decisions.single.action, ReconcileAction.dropTombstoned);
    });

    test('an add newer than the tombstone rev is accepted', () {
      final result = MemoryReconcile.reconcile(
        local: const [],
        remote: [rec('n_0002', 9, 'fp_new')],
        localTombstones: const [],
        remoteTombstones: [tomb('n_0002', 'fp_old', 7)],
      );
      expect(result.decisions.single.action, ReconcileAction.applyRemote);
    });

    test('same id, higher remote rev applies; lower keeps local', () {
      final result = MemoryReconcile.reconcile(
        local: [rec('n_0003', 10, 'fp_local', 'local text')],
        remote: [
          rec('n_0003', 12, 'fp_remote_a', 'remote newer'),
          rec('n_0003', 8, 'fp_remote_b', 'remote older'),
        ],
        localTombstones: const [],
        remoteTombstones: const [],
      );
      expect(result.decisions[0].action, ReconcileAction.applyRemote);
      expect(result.decisions[1].action, ReconcileAction.keepLocal);
    });

    test('equal rev + different content resolves deterministically', () {
      final a = rec('n_0004', 5, 'aaa', 'content A');
      final z = rec('n_0004', 5, 'zzz', 'content Z');
      // Both replicas run the same function; the greater fingerprint wins.
      for (final (local, remote) in [(a, z), (z, a)]) {
        final result = MemoryReconcile.reconcile(
          local: [local],
          remote: [remote],
          localTombstones: const [],
          remoteTombstones: const [],
        );
        expect(
          result.decisions.single.action,
          ReconcileAction.conflictResolved,
        );
        expect(result.decisions.single.winner!.fingerprint, 'zzz');
      }
    });

    test('at-least-once delivery dedups by id and by fingerprint', () {
      final result = MemoryReconcile.reconcile(
        local: [
          rec('n_0005', 3, 'fp_dup', 'same text'),
          rec('n_0006', 4, 'fp_same_text', 'same text'),
        ],
        remote: [rec('n_0005', 3, 'fp_dup', 'same text')],
        localTombstones: const [],
        remoteTombstones: const [],
      );
      expect(result.decisions.single.action, ReconcileAction.duplicate);
    });

    test('tombstone sets merge by union keeping the max deletedRev', () {
      final merged = MemoryReconcile.mergeTombstones(
        [tomb('n_0007', 'fp_x', 3), tomb('n_0008', 'fp_y', 9)],
        [tomb('n_0007', 'fp_x', 5), tomb('n_0009', 'fp_z', 1)],
      );
      expect(merged, hasLength(3));
      expect(merged.firstWhere((t) => t.id == 'n_0007').deletedRev, 5);
      expect(merged.firstWhere((t) => t.id == 'n_0008').deletedRev, 9);
      expect(merged.firstWhere((t) => t.id == 'n_0009').deletedRev, 1);
    });
  });
}
