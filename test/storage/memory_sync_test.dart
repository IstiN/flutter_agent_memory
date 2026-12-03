import 'dart:io';

import 'package:flutter_agent_memory/flutter_agent_memory.dart';
import 'package:test/test.dart';

import '../fake_llm_provider.dart';

/// GOAL #2607 item 3: the sync seam — offline op journal (E1), no-silent
/// drop on backend failure (E4/E5), reconcile-driven application.
void main() {
  late Directory tmp;
  late KBMemoryStore store;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('kb_sync_');
    store = KBMemoryStore.file(
      tmp.path,
      provider: FakeLlmProvider(const {}),
      source: 'test',
    );
  });

  tearDown(() async {
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  group('MemoryOpJournal', () {
    test(
      'E1: store writes land in the journal immediately (write-through)',
      () async {
        final note = await store.addNote(text: 'Queued fact.');
        final ops = await MemoryOpJournal(store.storage).pending();
        expect(ops, hasLength(1));
        expect(ops.single.op, 'upsert');
        expect(ops.single.id, note.id);
        expect(ops.single.content, contains('Queued fact.'));
        // The delete enqueues a delete op too.
        await store.deleteRecord(note.id);
        final after = await MemoryOpJournal(store.storage).pending();
        expect(after, hasLength(2));
        expect(after.last.op, 'delete');
      },
    );

    test('E4: a failed drain keeps the queue (never a silent drop)', () async {
      await store.addNote(text: 'Survives the outage.');
      final backend = _FailingBackend();
      final engine = MemorySyncEngine(store.storage, backend: backend);
      final result = await engine.sync();
      expect(result.ok, isFalse);
      expect(result.error, isNotNull);
      // The op is still queued for the next successful drain.
      expect(await MemoryOpJournal(store.storage).pending(), hasLength(1));
      // ... and a healthy backend drains it.
      final healthy = _FakeBackend();
      final second = await MemorySyncEngine(
        store.storage,
        backend: healthy,
      ).sync();
      expect(second.ok, isTrue);
      expect(second.pushedOps, 1);
      expect(await MemoryOpJournal(store.storage).pending(), isEmpty);
      expect(healthy.pushed, hasLength(1));
      expect(healthy.pushed.single.id, startsWith('n_0001'));
    });

    test('requeue dedups by id, a delete is never superseded by an upsert', () {
      final journal = MemoryOpJournal(store.storage);
      expect(
        journal.requeue([
          MemoryOp(
            seq: 1,
            op: 'upsert',
            type: 'note',
            id: 'n_0001',
            content: 'old',
            fingerprint: 'f1',
            ts: '',
          ),
          MemoryOp(
            seq: 2,
            op: 'upsert',
            type: 'note',
            id: 'n_0001',
            content: 'new',
            fingerprint: 'f2',
            ts: '',
          ),
          MemoryOp(
            seq: 3,
            op: 'delete',
            type: 'note',
            id: 'n_0002',
            content: '',
            fingerprint: '',
            ts: '',
          ),
          MemoryOp(
            seq: 1,
            op: 'upsert',
            type: 'note',
            id: 'n_0002',
            content: 'resurrect?',
            fingerprint: 'f3',
            ts: '',
          ),
        ]),
        completes,
      );
    });
  });

  group('MemorySyncEngine', () {
    test(
      'pull → reconcile → apply: remote adds land; clock observes',
      () async {
        final backend = _FakeBackend(
          records: [
            const ReconcileRecord(
              id: 'n_0042',
              type: 'note',
              rev: 12,
              fingerprint: 'fp_remote',
              content: '---\nrev: 12\ntype: note\n---\n\nRemote note.\n',
            ),
          ],
          clockValue: 12,
        );
        final engine = MemorySyncEngine(store.storage, backend: backend);
        final result = await engine.sync();
        expect(result.ok, isTrue);
        expect(result.appliedRemote, 1);
        final content = await store.storage.readEntity('note', 'n_0042');
        expect(content, contains('Remote note.'));
        // The local clock observed the remote revision (E7).
        expect(await store.clock.now(), 12);
      },
    );

    test(
      'delete wins over a stale remote add (AC3 through the engine)',
      () async {
        // Delete n_0001 locally BEFORE adding anything remotely.
        final backend = _FakeBackend(
          records: [
            const ReconcileRecord(
              id: 'n_0001',
              type: 'note',
              rev: 3,
              fingerprint: 'fp_stale',
              content: '---\nrev: 3\ntype: note\n---\n\nStale.\n',
            ),
          ],
          tombstones: [
            const MemoryDeletion(
              seq: 1,
              id: 'n_0001',
              type: 'note',
              fingerprint: 'whatever',
              deletedAt: '',
              text: '',
              deletedRev: 5,
            ),
          ],
        );
        final result = await MemorySyncEngine(
          store.storage,
          backend: backend,
        ).sync();
        expect(result.ok, isTrue);
        expect(result.droppedTombstoned, 1);
        expect(result.appliedRemote, 0);
        // The remote tombstone converged the local store to deleted.
        expect(await store.isDeleted('n_0001'), isTrue);
      },
    );

    test('no backend configured → explicit error, not silence', () async {
      final result = await MemorySyncEngine(store.storage).sync();
      expect(result.ok, isFalse);
      expect(result.error, contains('no hosted backend'));
    });
  });
}

class _FakeBackend implements HostedMemoryBackend {
  _FakeBackend({
    this.records = const [],
    this.tombstones = const [],
    this.clockValue = 0,
    this.throwOnPush = false,
  });

  final List<ReconcileRecord> records;
  final List<MemoryDeletion> tombstones;
  final int clockValue;
  final bool throwOnPush;
  final List<MemoryOp> pushed = [];

  @override
  Future<List<ReconcileRecord>> pullRecords({int sinceCursor = 0}) async =>
      records;

  @override
  Future<List<MemoryDeletion>> pullTombstones() async => tombstones;

  @override
  Future<void> pushOps(List<MemoryOp> ops) async {
    if (throwOnPush) throw Exception('backend offline');
    pushed.addAll(ops);
  }

  @override
  Future<int> remoteClock() async => clockValue;
}

class _FailingBackend implements HostedMemoryBackend {
  @override
  Future<List<ReconcileRecord>> pullRecords({int sinceCursor = 0}) async =>
      throw Exception('backend offline');

  @override
  Future<List<MemoryDeletion>> pullTombstones() async =>
      throw Exception('backend offline');

  @override
  Future<void> pushOps(List<MemoryOp> ops) async =>
      throw Exception('backend offline');

  @override
  Future<int> remoteClock() async => throw Exception('backend offline');
}
