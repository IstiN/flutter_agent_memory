import 'dart:io';

import 'package:flutter_agent_memory/flutter_agent_memory.dart';
import 'package:test/test.dart';

/// Issue #5: `gc` (purgeTombstones) must sweep tombstone-content files
/// whatever their name shape — including the double-fingerprint names a
/// projected tombstone gets when the id itself ends with a fingerprint.
void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('kb_gc_');
  });

  tearDown(() async {
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  test('purgeTombstones sweeps double-fingerprint tombstone names', () async {
    final notesDir = Directory('${tmp.path}/notes')
      ..createSync(recursive: true);
    final tombstone = File('${notesDir.path}/n_0789_ccad_de65fffa_de65fffa.md')
      ..writeAsStringSync('''
---
id: n_0789_ccad_de65fffa
tombstone: true
deletedAt: 2026-01-01T00:00:00Z
---

# Entity: n_0789_ccad_de65fffa

> 🪦 Deleted 2026-01-01T00:00:00Z.
''');
    final live = File('${notesDir.path}/n_0001_aaaa.md')
      ..writeAsStringSync('''
---
id: "n_0001_aaaa"
type: "note"
title: "live"
---

live note
''');
    final store = KBMemoryStore.file(tmp.path);
    final removed = await store.purgeTombstones();
    expect(removed, contains('n_0789_ccad_de65fffa_de65fffa'));
    expect(tombstone.existsSync(), isFalse);
    expect(live.existsSync(), isTrue, reason: 'live notes survive the sweep');
  });
}
