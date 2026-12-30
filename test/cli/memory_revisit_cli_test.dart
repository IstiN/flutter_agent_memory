import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_memory/flutter_agent_memory.dart';
import 'package:test/test.dart';

void main() {
  late Directory tmp;
  late String storeDir;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('kb_revisit_cli_');
    storeDir = '${tmp.path}/store';
    final store = KBMemoryStore.file(storeDir, source: 'agent');
    await store.addNote(
      text: 'Expired temporary rule',
      author: 'agent',
      validUntil: '2020-01-01T00:00:00Z',
      tags: ['dev-self-check'],
    );
    await store.addNote(
      text: 'Active durable architecture fact',
      author: 'agent',
      tags: ['review-watch', 'timers'],
    );
  });

  tearDown(() async {
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  Future<ProcessResult> runCli(List<String> args) => Process.run('dart', [
    'run',
    'bin/agent_memory.dart',
    'memory',
    'revisit',
    ...args,
  ]);

  test('dry-run reports expired note without deleting', () async {
    final res = await runCli(['-o', storeDir, '--json']);
    expect(res.exitCode, 0, reason: '${res.stderr}');
    final decoded = jsonDecode(res.stdout as String) as Map<String, dynamic>;
    expect(decoded['kept'], 1);
    expect((decoded['removals'] as List).length, 1);
    expect(decoded['applied'], 0);
  });

  test('--apply tombstones expired note via deletion ledger', () async {
    final res = await runCli(['-o', storeDir, '--apply', '--json']);
    expect(res.exitCode, 0, reason: '${res.stderr}');
    final decoded = jsonDecode(res.stdout as String) as Map<String, dynamic>;
    expect(decoded['applied'], 1);

    final store = KBMemoryStore.file(storeDir, source: 'agent');
    final active = await store.list(type: 'note');
    expect(active.length, 1);
    expect(active.single.text, 'Active durable architecture fact');
  });
}
