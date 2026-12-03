import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../utils/memory_utils.dart';
import 'kb_file_parser.dart';
import 'kb_storage.dart';
import 'memory_deletion_service.dart';
import 'memory_tombstone_store.dart';

/// Recovers memory notes from a git repository's history into the store
/// (GOAL #2607 item 0.5, AC9): every note that ever existed under the
/// legacy paths is restored with its original content (and therefore its
/// original date, which seeds the logical clock in task 1), tombstoned
/// notes are skipped (deletion wins), and duplicates by id or content
/// fingerprint are skipped. Every decision lands in the report — zero
/// silent losses.
///
/// Legacy layouts are the input: `memory/note/n_NNNN.md` live files and
/// `memory/deleted/<id>_<hash>.md` tombstone files (the pre-gh-2185 store
/// that lived inside the harness repo). The pass is idempotent: a second
/// run finds everything already in the store and reports only skips.
class MemoryHistoryRecovery {
  MemoryHistoryRecovery(
    this.store, {
    required this.repoDir,
    this.gitBinary = 'git',
    this.livePaths = defaultLivePaths,
    this.tombstonePaths = defaultTombstonePaths,
    this.deletions,
    KBFileParser? parser,
  }) : parser = parser ?? KBFileParser();

  /// Legacy paths of the flutter_agent_harness store (pre-gh-2185).
  static const List<String> defaultLivePaths = [
    'memory/note',
    'memory/question',
    'memory/answer',
  ];
  static const List<String> defaultTombstonePaths = ['memory/deleted'];

  final KbStorage store;
  final String repoDir;
  final String gitBinary;
  final List<String> livePaths;
  final List<String> tombstonePaths;
  final MemoryDeletionService? deletions;
  final KBFileParser parser;

  MemoryDeletionService get _deletions =>
      deletions ?? MemoryDeletionService(store);

  /// Runs the recovery pass. With [dryRun] the report is computed without
  /// writing anything to the store.
  Future<MemoryRecoveryReport> recover({bool dryRun = false}) async {
    final report = MemoryRecoveryReport();

    // 1. Tombstones: committed in history (full records read from blobs)
    //    plus the store's own — deletion facts that must win over history.
    final historyTombstoneDeletions = await _historyTombstoneDeletions();
    final tombstoneIds = <String>{};
    final tombstoneFps = <String>{};
    for (final d in historyTombstoneDeletions) {
      tombstoneIds.add(d.id);
      tombstoneFps.add(d.fingerprint);
    }
    report.tombstonesInHistory = historyTombstoneDeletions.length;
    final storeDeletions = await _deletions.allDeletions();
    for (final d in storeDeletions) {
      tombstoneIds.add(d.id);
      tombstoneFps.add(d.fingerprint);
    }
    if (!dryRun) {
      for (final d in historyTombstoneDeletions) {
        final known = storeDeletions.any(
          (x) => x.id == d.id && x.fingerprint == d.fingerprint,
        );
        if (known) continue;
        await _deletions.applyExternalTombstone(
          id: d.id,
          type: d.type,
          fingerprint: d.fingerprint,
          text: d.text,
        );
        report.tombstonesApplied++;
      }
    }

    // 2. Store's own live fingerprints (duplicate detection).
    final storeFps = <String>{};
    for (final type in const ['question', 'answer', 'note']) {
      for (final id in await store.listEntityIds(type)) {
        final content = await store.readEntity(type, id);
        if (content == null) continue;
        final text = parser.entityText(type, content);
        if (text != null) storeFps.add(memoryTextFingerprint(text));
      }
    }

    // 3. Walk the history of the live paths.
    final candidates = await _walkHistory(livePaths);
    report.commitsScanned = candidates.commits;
    report.pathsSeen = candidates.paths.length;

    // 4. Restore.
    final restoredFps = <String>{};
    for (final path in candidates.paths.keys) {
      final c = candidates.paths[path]!;
      final content = await _git(['show', '${c.lastContentCommit}:$path']);
      if (content == null || content.trim().isEmpty) {
        report.skipped.add(
          MemoryRecoverySkip(path: path, reason: 'unreadable'),
        );
        continue;
      }
      final type = _typeOf(path, content);
      final text = parser.entityText(type, content);
      if (text == null) {
        report.skipped.add(
          MemoryRecoverySkip(path: path, reason: 'unparseable'),
        );
        continue;
      }
      final fp = memoryTextFingerprint(text);
      final id = _idOf(path, content);
      if (tombstoneIds.contains(id) || tombstoneFps.contains(fp)) {
        report.skipped.add(
          MemoryRecoverySkip(
            id: id,
            path: path,
            reason: 'tombstoned',
            detail: 'deletion recorded in history tombstones',
          ),
        );
        continue;
      }
      if (storeFps.contains(fp) || restoredFps.contains(fp)) {
        report.skipped.add(
          MemoryRecoverySkip(
            id: id,
            path: path,
            reason: 'duplicate',
            detail: 'same content already in the store',
          ),
        );
        continue;
      }
      if (await store.readEntity(type, id) != null) {
        report.skipped.add(
          MemoryRecoverySkip(
            id: id,
            path: path,
            reason: 'duplicate',
            detail: 'id already present in the store',
          ),
        );
        continue;
      }
      restoredFps.add(fp);
      if (dryRun) {
        report.restored.add(
          MemoryRecoveryRecord(id: id, path: path, date: c.addedAt ?? ''),
        );
        continue;
      }
      await store.writeEntity(type, id, content);
      report.restored.add(
        MemoryRecoveryRecord(id: id, path: path, date: c.addedAt ?? ''),
      );
    }
    report.restored.sort((a, b) => a.date.compareTo(b.date));
    return report;
  }

  // --- internals -----------------------------------------------------------

  /// Full tombstone records from the history's deleted-path blobs (the
  /// latest content of each tombstone file; the filename suffix only
  /// carries the 8-hex prefix, the blob has the full fingerprint).
  Future<List<MemoryDeletion>> _historyTombstoneDeletions() async {
    final walk = await _walkHistory(tombstonePaths);
    final byKey = <String, MemoryDeletion>{};
    for (final path in walk.paths.keys) {
      final c = walk.paths[path]!;
      if (c.lastContentCommit.isEmpty) continue;
      final content = await _git(['show', '${c.lastContentCommit}:$path']);
      if (content == null) continue;
      final d = MemoryTombstoneStore.parseDeletedFile(
        path.split('/').last,
        content,
      );
      if (d != null) byKey['${d.id}|${d.fingerprint}'] = d;
    }
    final list = byKey.values.toList()..sort((a, b) => a.id.compareTo(b.id));
    return list;
  }

  Future<_HistoryWalk> _walkHistory(List<String> paths) async {
    final out = await _git([
      'log',
      '--all',
      '--reverse',
      '--date-order',
      '--format=%H%x1f%cI',
      '--name-status',
      '--',
      ...paths,
    ]);
    final walk = _HistoryWalk();
    if (out == null || out.isEmpty) return walk;
    var currentCommit = '';
    var currentDate = '';
    for (final line in out.split('\n')) {
      if (line.trim().isEmpty) continue;
      final parts = line.split('\x1f');
      if (parts.length == 2 && RegExp(r'^[0-9a-f]{40}$').hasMatch(parts[0])) {
        currentCommit = parts[0];
        currentDate = parts[1];
        walk.commits++;
        continue;
      }
      final tab = line.indexOf('\t');
      if (tab <= 0) continue;
      final status = line.substring(0, tab).trim();
      final path = line.substring(tab + 1).trim();
      if (path.isEmpty) continue;
      final state = walk.paths.putIfAbsent(path, () => _PathHistory());
      if (status.startsWith('D')) {
        state.lastOp = 'D';
        continue;
      }
      state.lastOp = 'M';
      state.lastContentCommit = currentCommit;
      state.addedAt ??= currentDate;
    }
    return walk;
  }

  Future<String?> _git(List<String> args) async {
    final result = await Process.run(gitBinary, ['-C', repoDir, ...args]);
    if (result.exitCode != 0) return null;
    return result.stdout as String;
  }

  String _typeOf(String path, String content) {
    final raw = RegExp(
      r'^type:[ \t]*(\S+)',
      multiLine: true,
    ).firstMatch(content)?.group(1);
    if (raw != null) {
      return raw.replaceAll('"', '').replaceAll("'", '').toLowerCase();
    }
    final dir = path.split('/').length >= 2
        ? path.split('/')[path.split('/').length - 2]
        : '';
    if (dir.startsWith('note')) return 'note';
    if (dir.startsWith('question')) return 'question';
    if (dir.startsWith('answer')) return 'answer';
    return typeFromId(_idOf(path, content)) ?? 'note';
  }

  String _idOf(String path, String content) {
    final raw = RegExp(
      r'^id:[ \t]*(\S+)',
      multiLine: true,
    ).firstMatch(content)?.group(1);
    if (raw != null) {
      final id = raw.replaceAll('"', '').replaceAll("'", '');
      if (id.isNotEmpty) return id;
    }
    return path.split('/').last.replaceAll('.md', '');
  }
}

/// A restored note: its id, the history path it came from, and the
/// original date (frontmatter date wins; the first-commit date is the
/// fallback recorded for the logical clock seed).
class MemoryRecoveryRecord {
  final String id;
  final String path;
  final String date;
  const MemoryRecoveryRecord({
    required this.id,
    required this.path,
    required this.date,
  });
}

/// A note deliberately NOT restored, with the reason — the "no silent
/// losses" contract: tombstoned / duplicate / unreadable / unparseable.
class MemoryRecoverySkip {
  final String? id;
  final String path;
  final String reason;
  final String? detail;
  const MemoryRecoverySkip({
    this.id,
    required this.path,
    required this.reason,
    this.detail,
  });
}

/// Outcome of a recovery pass (also the removal/import report format of
/// AC9 — "restored vs skipped, with reasons").
class MemoryRecoveryReport {
  final List<MemoryRecoveryRecord> restored = [];
  final List<MemoryRecoverySkip> skipped = [];
  int commitsScanned = 0;
  int pathsSeen = 0;
  int tombstonesInHistory = 0;
  int tombstonesApplied = 0;

  Map<String, int> get skipsByReason {
    final map = <String, int>{};
    for (final s in skipped) {
      map[s.reason] = (map[s.reason] ?? 0) + 1;
    }
    return map;
  }

  Map<String, Object?> toJson() => {
    'restored': restored
        .map((r) => {'id': r.id, 'path': r.path, 'date': r.date})
        .toList(),
    'skipped': skipped
        .map(
          (s) => {
            'id': s.id,
            'path': s.path,
            'reason': s.reason,
            'detail': s.detail,
          },
        )
        .toList(),
    'commitsScanned': commitsScanned,
    'pathsSeen': pathsSeen,
    'tombstonesInHistory': tombstonesInHistory,
    'tombstonesApplied': tombstonesApplied,
  };

  String summary() {
    final skips = skipsByReason.entries
        .map((e) => '${e.value} ${e.key}')
        .join(', ');
    return 'recovery: restored ${restored.length}, '
        'skipped ${skipped.length}${skips.isEmpty ? '' : ' ($skips)'}, '
        'tombstones $tombstonesInHistory history / $tombstonesApplied applied, '
        'commits $commitsScanned, paths $pathsSeen';
  }

  @override
  String toString() =>
      '$summary\n${const JsonEncoder.withIndent('  ').convert(toJson())}';
}

class _PathHistory {
  String? addedAt;
  String lastOp = '';
  String lastContentCommit = '';
}

class _HistoryWalk {
  final Map<String, _PathHistory> paths = {};
  int commits = 0;
}
