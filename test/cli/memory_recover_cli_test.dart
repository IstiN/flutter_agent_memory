import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// GOAL #2607: the `memory recover` CLI must actually reach
/// [MemoryHistoryRecovery] — regression for the silent-no-op bug where the
/// subcommand was registered but never dispatched (rc=0, zero output).
/// Runs the real binary against a fixture git repo (fake store, fake repo).
void main() {
  final gitAvailable = _gitAvailable();

  late Directory tmp;
  late Directory repoDir;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('kb_recover_cli_');
    repoDir = Directory('${tmp.path}/repo');
    await repoDir.create(recursive: true);
  });

  tearDown(() async {
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  Future<void> git(List<String> args) async {
    final result = await Process.run('git', [
      '-C',
      repoDir.path,
      ...args,
    ], environment: const {
      'GIT_AUTHOR_NAME': 'Test',
      'GIT_AUTHOR_EMAIL': 'test@example.com',
      'GIT_COMMITTER_NAME': 'Test',
      'GIT_COMMITTER_EMAIL': 'test@example.com',
    });
    expect(result.exitCode, 0, reason: '$args → ${result.stderr}');
  }

  /// Legacy-layout history with one note under `memory/note/`.
  Future<void> buildFixture() async {
    await git(['init', '-q']);
    await git(['symbolic-ref', 'HEAD', 'refs/heads/main']);
    final notes = Directory('${repoDir.path}/memory/note');
    notes.createSync(recursive: true);
    File('${notes.path}/n_0001.md').writeAsStringSync('''
---
id: "n_0001"
type: "note"
date: "2026-08-16T21:12:15Z"
---

# Note: n_0001

Legacy fact.
''');
    await git(['add', '-A']);
    await git(['commit', '-q', '-m', 'base']);
  }

  Future<ProcessResult> runCli(List<String> args) => Process.run('dart', [
    'run',
    'bin/agent_memory.dart',
    'memory',
    'recover',
    ...args,
  ]);

  test(
    'dispatches to the library: human-readable report printed, store written',
    () async {
      await buildFixture();
      final result = await runCli([
        '-o',
        '${tmp.path}/store',
        '--repo',
        repoDir.path,
      ]);
      expect(result.exitCode, 0, reason: result.stderr);
      final stdout = result.stdout as String;
      // The no-op bug produced ZERO output; the report must be there.
      expect(stdout, contains('recovery: restored 1'));
      expect(stdout, contains('+ n_0001'));
      // The store actually received the note (non-empty store dir).
      final storeDir = Directory('${tmp.path}/store');
      expect(
        storeDir.listSync(recursive: true).whereType<File>(),
        isNotEmpty,
      );
    },
    skip: gitAvailable ? false : 'git binary not available',
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    '--json emits the AC9 audit document with per-skip id/path/reason',
    () async {
      await buildFixture();
      // A legacy tombstone so the JSON shows a skip tuple too.
      final fp = _stableFingerprint('Legacy fact.');
      File(
        '${repoDir.path}/memory/deleted/n_0002_${fp.substring(0, 8)}.md',
      )
        ..parent.createSync(recursive: true)
        ..writeAsStringSync('''
---
id: n_0002
fingerprint: $fp
type: note
---

Deleted legacy fact.
''');
      await git(['add', '-A']);
      await git(['commit', '-q', '-m', 'tombstone']);

      final result = await runCli([
        '-o',
        '${tmp.path}/store',
        '--repo',
        repoDir.path,
        '--json',
      ]);
      expect(result.exitCode, 0, reason: result.stderr);
      final json =
          jsonDecode(result.stdout as String) as Map<String, Object?>;
      expect((json['restored'] as List), hasLength(1));
      // commitsScanned counts commits touching the live paths; the
      // tombstone commit only touches memory/deleted and shows up as
      // an applied tombstone instead.
      expect(json['commitsScanned'], 1);
      expect(json['tombstonesApplied'], 1);
    },
    skip: gitAvailable ? false : 'git binary not available',
    timeout: const Timeout(Duration(minutes: 3)),
  );

  test(
    'top-level help points at the memory subcommands (recover discoverable)',
        () async {
      final result = await Process.run('dart', [
        'run',
        'bin/agent_memory.dart',
        'memory',
        '--help',
      ]);
      final stdout = result.stdout as String;
      expect(stdout, contains('recover'));
      expect(
        stdout,
        contains('Recover legacy memory notes from git history'),
      );
    },
    timeout: const Timeout(Duration(minutes: 3)),
  );
}

/// Deterministic test-only fingerprint (same normalization as the store's
/// dedup hash would produce for the body text in the fixture tombstone).
String _stableFingerprint(String text) {
  // The recovery pass reads the tombstone's own frontmatter fingerprint,
  // so any 8-hex suffix works for the fixture; the full value goes into
  // the file content verbatim.
  return 'a1b2c3d4e5f60102030405060708091011121314151617181920212223242526'
      .substring(0, 64);
}

bool _gitAvailable() {
  try {
    return Process.runSync('git', ['--version']).exitCode == 0;
  } catch (_) {
    return false;
  }
}
