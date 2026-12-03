import 'kb_storage.dart';

/// Lamport-style logical clock for a memory store (GOAL #2607 items 1-2).
///
/// Every write (add/update/delete) ticks the clock and stamps the written
/// record with the new revision (`rev:` frontmatter field on the entity,
/// `deletedRev:` on tombstones). Merges observe remote revisions — the
/// counter takes the max — so two replicas that exchange state agree on
/// ordering without trusting wall clocks (E7: clock skew between machines
/// is irrelevant; only logical clocks matter).
///
/// The counter file (`MEMORY.clock`) is a local accelerator kept out of
/// git like the other derivatives: a fresh store simply observes the
/// revisions of whatever it imports, and the hosted store (the source of
/// truth in the sync design) carries the authoritative counter.
///
/// The revision travels inside the record's markdown frontmatter as a
/// plain `rev: N` line, so it survives every projection (git files,
/// hosted store, op journal) without touching the entity models.
class MemoryClock {
  MemoryClock(this.storage);

  static const String clockFile = 'MEMORY.clock';

  final KbStorage storage;
  int _counter = 0;
  bool _loaded = false;

  /// Reads the current counter without ticking.
  Future<int> now() async {
    await _load();
    return _counter;
  }

  /// Increments and returns the new revision.
  Future<int> tick() async {
    await _load();
    _counter += 1;
    await _save();
    return _counter;
  }

  /// Observes a revision seen on a record from elsewhere: the counter
  /// takes the max. Returns the observed max.
  Future<int> observe(int rev) async {
    await _load();
    if (rev > _counter) {
      _counter = rev;
      await _save();
    }
    return _counter;
  }

  Future<void> _load() async {
    if (_loaded) return;
    final raw = await storage.readFile(clockFile);
    _counter = int.tryParse(raw?.trim() ?? '') ?? 0;
    _loaded = true;
  }

  Future<void> _save() async {
    await storage.writeFile(clockFile, '$_counter\n');
  }

  /// Reads the `rev:` frontmatter field of a record's markdown; absent
  /// (legacy records) means revision 0.
  static int revOf(String content) {
    final match = RegExp(
      r'^rev:[ \t]*(\d+)',
      multiLine: true,
    ).firstMatch(content);
    if (match == null) return 0;
    return int.tryParse(match.group(1)!) ?? 0;
  }

  /// Returns [content] with the `rev:` frontmatter field set to [rev] —
  /// replacing an existing line or inserting one right after the opening
  /// `---`. Pure string transform, deterministic.
  static String withRev(String content, int rev) {
    final match = RegExp(
      r'^rev:[ \t]*\d+[ \t]*$',
      multiLine: true,
    ).firstMatch(content);
    if (match != null) {
      return content.replaceRange(match.start, match.end, 'rev: $rev');
    }
    // Insert after the opening frontmatter delimiter (first line).
    final lines = content.split('\n');
    if (lines.isNotEmpty && lines.first.trim() == '---') {
      lines.insert(1, 'rev: $rev');
      return lines.join('\n');
    }
    // No frontmatter at all — prepend one.
    return '---\nrev: $rev\n---\n\n$content';
  }
}
