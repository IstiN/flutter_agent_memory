import 'dart:async';
import 'dart:io';

import '../utils/memory_utils.dart';
import 'kb_file_parser.dart';
import 'kb_storage.dart';
import 'memory_deletion_service.dart';
import 'memory_tombstone_store.dart';

/// The git file layer of the memory store (GOAL #2607, items 0 + AC12).
///
/// Two directions over a plain directory (the git-mirrored tree):
///
/// - [projectTo] — store → files, run on a mirror pass (a quiet window):
///   every live record becomes a content-addressed
///   `<entityDir>/<id>_<fingerprint8>.md`, every tombstone becomes
///   `deleted/<id>_<fingerprint8>.md`, and files whose fingerprint no
///   longer matches the store's current winner are REMOVED (an edit is a
///   RENAME: create the new file, remove the old one) — the git layer
///   converges to the tombstone/winner state, so a fresh checkout never
///   resurrects a deleted note or a stale edit.
/// - [importFrom] — files → store, run at boot (AC8): a fresh checkout
///   without a hosted backend sees the mirrored notes; import is idempotent
///   by id and fingerprint, and tombstones always win over live content.
///
/// Git-layer principles (owner revision v1.1 + AC12):
///
/// 1. **One file per note.** Live notes and tombstones are per-note files —
///    an add/delete/edit touches only its own file, so parallel operations
///    on different notes can never conflict in git.
/// 2. **Content-addressed names (AC12).** The file name is a pure function
///    of `(id, fingerprint)` where the fingerprint is the same content hash
///    the store already uses for dedup (8 hex chars, matching the legacy
///    `memory/deleted/n_NNNN_<hash>.md` format 1:1): identical content on
///    two runners produces the identical file name and merges trivially;
///    divergent edits coexist peacefully as two files until the hosted
///    layer's logical clocks pick the winner — the next mirror pass leaves
///    exactly one live file per id, with the winner's fingerprint.
/// 3. **No shared mutable indexes.** `MEMORY.md` and `DELETIONS.md` are
///    derived artifacts: the mirror REGENERATES them from the store on
///    every pass and NEVER merges them. Facts live in per-note files only;
///    the import path reconstructs the store's ledger from `deleted/`
///    files (via [MemoryDeletionService.applyExternalTombstone]), never
///    from a shared ledger file. The derived files are deliberately NOT
///    committed (`MemoryRepoInit.derivativeFiles`) — an index that cannot
///    be merged cannot conflict, and any state is valid because the next
///    pass overwrites it. `merge=ours` was rejected: it still produces
///    merge commits and silently drops the other side for zero benefit.
/// 4. **The store is the source of truth, git is a projection.** A mirror
///    pass is pull → regenerate from store → push; a push conflict is
///    resolved by regenerating again (never a manual merge). The last
///    mirror pass wins for concurrent edits of the same note.
///
/// A mirrored markdown file and its base name.
typedef MirrorMarkdownFile = ({File file, String base});

/// Entity directory names are configurable so both the package layout
/// (`questions/answers/notes`) and the harness layout
/// (`question/answer/note`) can be mirrored.
class MemoryFileMirror {
  MemoryFileMirror(
    this.store, {
    this.deletions,
    Map<String, String>? entityDirs,
    KBFileParser? parser,
  }) : entityDirs = entityDirs ?? standardEntityDirs,
       parser = parser ?? KBFileParser();

  static const Map<String, String> standardEntityDirs = {
    'question': 'questions',
    'answer': 'answers',
    'note': 'notes',
  };

  /// Harness-style singular layout (`.fah/memory/note/`, …).
  static const Map<String, String> singularEntityDirs = {
    'question': 'question',
    'answer': 'answer',
    'note': 'note',
  };

  static const String deletedDirName = MemoryDeletionService.deletedDir;
  static const String ledgerFileName = MemoryDeletionService.ledgerFile;

  final KbStorage store;
  final MemoryDeletionService? deletions;
  final Map<String, String> entityDirs;
  final KBFileParser parser;

  MemoryDeletionService get _deletions =>
      deletions ?? MemoryDeletionService(store);

  /// Content-addressed mirror file name (AC12): pure function of
  /// `(id, fingerprint)`; the fingerprint is shortened to the same 8 hex
  /// chars the tombstone format uses, so legacy `n_NNNN_<hash>.md` names
  /// map 1:1.
  static String entityFileName(String id, String fingerprint) =>
      '${id}_${fingerprint.substring(0, 8)}.md';

  /// Extracts the record id from a mirror file name: strips the trailing
  /// 8-hex fingerprint suffix when present, otherwise the whole base is
  /// the id (legacy bare `n_NNNN.md` layout).
  static String idFromEntityFileName(String baseName) {
    final m = RegExp(r'^(.*)_[0-9a-fA-F]{8}\.md$').firstMatch(baseName);
    return m?.group(1) ?? baseName.replaceAll('.md', '');
  }

  static String? _fingerprintFromEntityFileName(String baseName) {
    final m = RegExp(r'^.*_([0-9a-fA-F]{8})\.md$').firstMatch(baseName);
    return m?.group(1);
  }

  /// The `.md` files of a mirrored entity directory as (file, baseName),
  /// sorted for deterministic iteration.
  /// Live entity directories of [dir]: entity type -> its `.md` files.
  Map<String, List<MirrorMarkdownFile>> _entityFiles(Directory dir) {
    final result = <String, List<MirrorMarkdownFile>>{};
    for (final entry in entityDirs.entries) {
      final files = _markdownFiles(Directory('${dir.path}/${entry.value}'));
      if (files.isNotEmpty) result[entry.key] = files;
    }
    return result;
  }

  static List<MirrorMarkdownFile> _markdownFiles(Directory dir) {
    if (!dir.existsSync()) return const [];
    return dir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.md'))
        .map((f) => (file: f, base: f.uri.pathSegments.last))
        .toList()
      ..sort((a, b) => a.base.compareTo(b.base));
  }

  /// Projects the current store state into [dir].
  Future<MemoryMirrorReport> projectTo(Directory dir) async {
    final report = MemoryMirrorReport();
    await dir.create(recursive: true);
    for (final entry in entityDirs.entries) {
      await Directory('${dir.path}/${entry.value}').create(recursive: true);
    }
    await Directory('${dir.path}/$deletedDirName').create(recursive: true);

    // id -> (type, fingerprint of the current winner content).
    final winners = <String, ({String type, String fingerprint})>{};
    for (final entry in entityDirs.entries) {
      for (final id in await store.listEntityIds(entry.key)) {
        final content = await store.readEntity(entry.key, id);
        if (content == null) continue; // tombstoned — sweep handles the file
        final text = parser.entityText(entry.key, content);
        if (text == null) continue; // unparseable content is not projected
        winners[id] = (
          type: entry.key,
          fingerprint: memoryTextFingerprint(text),
        );
      }
    }

    // 1. Live content — write (or rename to) the winner file.
    for (final entry in winners.entries) {
      final id = entry.key;
      final type = entry.value.type;
      final fp = entry.value.fingerprint;
      final content = await store.readEntity(type, id);
      if (content == null) continue;
      final winner = File(
        '${dir.path}/${entityDirs[type]}/${entityFileName(id, fp)}',
      );
      if (!winner.existsSync() || winner.readAsStringSync() != content) {
        await winner.writeAsString(content);
        report.writtenFiles++;
      }
    }

    // 2. Convergence sweep: keep exactly one live file per id — the
    // winner's; remove files of deleted/vanished ids and stale-fingerprint
    // files (the rename's old half, a lost divergence, a legacy bare name).
    for (final entry in _entityFiles(dir).entries) {
      for (final (:file, :base) in entry.value) {
        final id = idFromEntityFileName(base);
        final winner = winners[id];
        if (winner == null || winner.type != entry.key) {
          file.deleteSync();
          report.removedFiles++;
          continue;
        }
        final fpSuffix = _fingerprintFromEntityFileName(base);
        if (fpSuffix == null ||
            fpSuffix != winner.fingerprint.substring(0, 8)) {
          file.deleteSync();
          report.removedFiles++;
        }
      }
    }

    // 3. Tombstone records (per-note files — regenerated, never merged).
    for (final d in await _deletions.allDeletions()) {
      final file = File(
        '${dir.path}/${MemoryDeletionService.deletedFileName(d.id, d.fingerprint)}',
      );
      final expected = MemoryDeletionService.parseDeletedFile(
        file.uri.pathSegments.last,
        file.existsSync() ? file.readAsStringSync() : '',
      );
      if (expected == null ||
          expected.fingerprint != d.fingerprint ||
          expected.text != d.text) {
        await file.writeAsString(MemoryTombstoneStore.formatDeletedFile(d));
        report.writtenFiles++;
      }
    }
    // 4. Legacy ledger — a derived artifact: regenerate wholesale.
    final ledger = await store.readFile(ledgerFileName);
    if (ledger != null) {
      final ledgerFile = File('${dir.path}/$ledgerFileName');
      if (!ledgerFile.existsSync() || ledgerFile.readAsStringSync() != ledger) {
        await ledgerFile.writeAsString(ledger);
        report.writtenFiles++;
      }
    }
    return report;
  }

  /// Imports the mirrored [dir] into the store (boot path). Idempotent:
  /// content already present (by id or fingerprint) is skipped; tombstone
  /// facts come exclusively from the per-note `deleted/` files — a shared
  /// ledger file is never merged (principle 3).
  Future<MemoryMirrorReport> importFrom(Directory dir) async {
    final report = MemoryMirrorReport();
    final tombstoneFps = <String>{};
    final tombstoneIds = <String>{};
    for (final d in await _deletions.allDeletions()) {
      tombstoneFps.add(d.fingerprint);
      tombstoneIds.add(d.id);
    }

    // 1. Tombstones carried by the mirror — they win over everything.
    final deletedTarget = Directory('${dir.path}/$deletedDirName');
    if (deletedTarget.existsSync()) {
      for (final (:file, :base) in _markdownFiles(deletedTarget)) {
        final d = MemoryDeletionService.parseDeletedFile(
          base,
          file.readAsStringSync(),
        );
        if (d == null) {
          report.skippedUnparseable++;
          continue;
        }
        if (tombstoneFps.contains(d.fingerprint)) continue;
        await _deletions.applyExternalTombstone(
          id: d.id,
          type: d.type,
          fingerprint: d.fingerprint,
          text: d.text,
          deletedAt: d.deletedAt,
        );
        tombstoneFps.add(d.fingerprint);
        tombstoneIds.add(d.id);
        report.importedTombstones++;
      }
    }

    // 2. Live notes.
    for (final entry in _entityFiles(dir).entries) {
      for (final (:file, :base) in entry.value) {
        final id = idFromEntityFileName(base);
        final content = file.readAsStringSync();
        if (tombstoneIds.contains(id) || await _deletions.isDeleted(id)) {
          report.skippedTombstoned++;
          // Convergence: a tombstoned note must not survive as a file.
          file.deleteSync();
          report.removedFiles++;
          continue;
        }
        final text = parser.entityText(entry.key, content);
        final fp = text == null ? null : memoryTextFingerprint(text);
        if (text == null) {
          report.skippedUnparseable++;
          continue;
        }
        if (tombstoneFps.contains(fp)) {
          // The same content was deleted under another id: deletion wins.
          file.deleteSync();
          report.removedFiles++;
          report.skippedTombstoned++;
          continue;
        }
        if (await store.readEntity(entry.key, id) != null) {
          report.skippedDuplicate++;
          continue;
        }
        await store.writeEntity(entry.key, id, content);
        report.importedRecords++;
      }
    }
    return report;
  }
}

/// Counts of what a mirror pass or import changed (and skipped, with the
/// reason class: tombstoned / duplicate / unparseable) — the "zero silent
/// losses" contract of GOAL #2607.
class MemoryMirrorReport {
  int writtenFiles = 0;
  int removedFiles = 0;
  int importedRecords = 0;
  int importedTombstones = 0;
  int skippedTombstoned = 0;
  int skippedDuplicate = 0;
  int skippedUnparseable = 0;

  bool get isNoOp =>
      writtenFiles == 0 &&
      removedFiles == 0 &&
      importedRecords == 0 &&
      importedTombstones == 0;

  @override
  String toString() =>
      'MemoryMirrorReport(written: $writtenFiles, removed: $removedFiles, '
      'imported: $importedRecords records / $importedTombstones tombstones, '
      'skipped: $skippedTombstoned tombstoned, $skippedDuplicate duplicate, '
      '$skippedUnparseable unparseable)';
}
