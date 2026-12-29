import 'dart:io';

import 'package:flutter_agent_memory/flutter_agent_memory.dart';
import 'package:test/test.dart';

import '../fake_llm_provider.dart';

/// GOAL #2607 owner-feedback contract (issue #6), 0.2.6: write results,
/// upsert semantics, sensitive marking, preview, duplicate lookup, merge.
void main() {
  late Directory tmp;
  late KBMemoryStore store;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('kb_ux_');
    store = KBMemoryStore.file(
      tmp.path,
      provider: FakeLlmProvider(const {}),
      source: 'test',
    );
  });

  tearDown(() async {
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  group('remember* (upsert)', () {
    test(
      'first call creates, second call returns the existing record',
      () async {
        final first = await store.rememberNote('Tesla is my car.');
        expect(first.created, isTrue);
        expect(first.matchedBy, isNull);

        final second = await store.rememberNote('Tesla is my car.');
        expect(second.created, isFalse);
        expect(second.matchedBy, 'fingerprint');
        expect(second.record.id, first.record.id, reason: 'stable ids');
        // Exactly one record in the store.
        expect(await store.list(), hasLength(1));
      },
    );

    test('rememberAnswer/rememberQuestion normalize the same way', () async {
      final a = await store.rememberAnswer('Tesla is my car.');
      expect(a.created, isTrue);
      final again = await store.rememberAnswer('  Tesla   is my car.  ');
      expect(again.created, isFalse);
      expect(again.record.id, a.record.id);
      final q = await store.rememberQuestion('Charge at home?');
      expect(q.created, isTrue);
    });

    test(
      'tombstoned text: deleted stays deleted (matchedBy=tombstone)',
      () async {
        final created = await store.rememberNote('Old address fact.');
        await store.deleteRecord(created.record.id);
        final again = await store.rememberNote('Old address fact.');
        expect(again.created, isFalse);
        expect(again.matchedBy, 'tombstone');
        expect(await store.list(), isEmpty);
      },
    );
  });

  group('preview (dry-run)', () {
    test('previewNote explains the write without touching the store', () async {
      final preview = await store.previewNote('Previewed fact.');
      expect(preview.created, isTrue);
      expect(preview.record.text, contains('Previewed fact'));
      // Zero writes: the store dir holds no entity files.
      final entityFiles = Directory(tmp.path)
          .listSync(recursive: true)
          .whereType<File>()
          .where((f) => f.path.contains('/notes/'))
          .toList();
      expect(entityFiles, isEmpty);
    });

    test(
      'preview of a duplicate reports created=false with the existing id',
      () async {
        final created = await store.rememberNote('Known fact.');
        final preview = await store.previewNote('Known fact.');
        expect(preview.created, isFalse);
        expect(preview.matchedBy, 'fingerprint');
        expect(preview.record.id, created.record.id);
      },
    );
  });

  group('sensitive marking', () {
    test('flag round-trips through frontmatter and list filter', () async {
      final plain = await store.rememberNote('Public fact.');
      final secret = await store.rememberNote(
        'Home address is somewhere.',
        sensitive: true,
      );
      expect(secret.record.sensitive, isTrue);
      expect(plain.record.sensitive, isFalse);

      final sensitiveOnly = await store.list(sensitive: true);
      expect(sensitiveOnly.map((r) => r.id), [secret.record.id]);
      final clear = await store.list(sensitive: false);
      expect(clear.map((r) => r.id), [plain.record.id]);

      // Frontmatter carries the flag for the git/mirror layer.
      final content = await store.storage.readEntity('note', secret.record.id);
      expect(content, contains('sensitive: true'));
    });

    test('updateRecord can flip the flag both ways', () async {
      final note = await store.rememberNote('Switchable fact.');
      final marked = await store.updateRecord(note.record.id, sensitive: true);
      expect(marked.sensitive, isTrue);
      final cleared = await store.updateRecord(
        note.record.id,
        sensitive: false,
      );
      expect(cleared.sensitive, isFalse);
      // Content update preserves the existing flag unless explicitly changed.
      await store.updateRecord(note.record.id, sensitive: true);
      final updated = await store.updateRecord(
        note.record.id,
        text: 'New text.',
      );
      expect(updated.sensitive, isTrue);
      expect(updated.text, 'New text.');
    });

    test(
      'the interim `sensitive` tag also matches the filter (0.2.5 compat)',
      () async {
        final tagged = await store.addNote(
          text: 'Tagged sensitive fact.',
          tags: ['sensitive'],
        );
        final found = await store.list(sensitive: true);
        expect(found.map((r) => r.id), contains(tagged.id));
      },
    );
  });

  group('findDuplicate + mergeRecords', () {
    test(
      'mergeRecords unions tags, keeps the keep-id text, tombstones drops',
      () async {
        final keep = await store.rememberNote('Tesla is a car.', tags: ['car']);
        final dup = await store.addNote(
          text: 'Tesla, my favourite car brand.',
          tags: ['tesla'],
        );
        expect(dup.id, isNot(keep.record.id));

        final merged = await store.mergeRecords(keep.record.id, [dup.id]);
        expect(merged.tags.toSet(), containsAll(['car', 'tesla']));
        expect(merged.text, contains('Tesla is a car.'));
        // The dropped record is tombstoned (recoverable), not lost silently.
        expect(await store.isDeleted(dup.id), isTrue);
        expect(await store.list(), hasLength(1));
        // Idempotent: second merge with the same (gone) id is a no-op.
        final again = await store.mergeRecords(keep.record.id, [dup.id]);
        expect(again.id, keep.record.id);
      },
    );

    test('appendText concatenates distinct texts', () async {
      final a = await store.rememberNote('Battery is good.');
      final b = await store.addNote(text: 'Range is 400 km.');
      final merged = await store.mergeRecords(a.record.id, [
        b.id,
      ], appendText: true);
      expect(merged.text, contains('Battery is good.'));
      expect(merged.text, contains('Range is 400 km.'));
    });

    test('merging different entity types is an explicit error', () async {
      final note = await store.rememberNote('A note.');
      final answer = await store.rememberAnswer('An answer.');
      expect(
        () => store.mergeRecords(note.record.id, [answer.record.id]),
        throwsArgumentError,
      );
    });
  });

  test('MemoryCapabilities advertises the contract', () {
    expect(MemoryCapabilities.writeResults, isTrue);
    expect(MemoryCapabilities.sensitive, isTrue);
    expect(MemoryCapabilities.preview, isTrue);
    expect(MemoryCapabilities.merge, isTrue);
    expect(MemoryCapabilities.findDuplicate, isTrue);
    expect(MemoryCapabilities.search, isTrue);
    expect(MemoryCapabilities.aliases, isTrue);
    expect(MemoryCapabilities.embeddings, isTrue);
    expect(MemoryCapabilities.server, isTrue);
    expect(MemoryCapabilities.httpClient, isTrue);
  });

  test(
    'REGRESSION: MemoryCapabilities.version stays in lockstep with pubspec',
    () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      final match = RegExp(
        r'^version:[ \t]*(\S+)',
        multiLine: true,
      ).firstMatch(pubspec);
      expect(match, isNotNull, reason: 'pubspec must declare a version');
      expect(
        MemoryCapabilities.version,
        match!.group(1),
        reason:
            'MemoryCapabilities.version must equal the package version — '
            'a release must never ship stale capability flags',
      );
    },
  );
}
