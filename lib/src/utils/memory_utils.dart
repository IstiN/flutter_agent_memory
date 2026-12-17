import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../models/memory_level.dart';
import '../models/note.dart';

/// Normalizes a memory text for duplicate detection.
///
/// Collapses whitespace, strips leading bullets and dates, lower-cases, and
/// removes trailing provenance markers like `(said in ...)`.
String normalizeMemoryText(String text) {
  var cleaned = text
      .replaceAll(RegExp(r'\s+'), ' ')
      .trim()
      .replaceAll(RegExp(r'^[\-*•]\s*'), '')
      .replaceAll(RegExp(r'^\(\d{4}-\d{2}-\d{2}\)\s*'), '')
      .replaceAll(
        RegExp(r'\s+\(said in [^)]+\)\s*$', caseSensitive: false),
        '',
      );
  return cleaned.toLowerCase();
}

/// Computes a SHA-256 hash of [content] and returns it as a hex string.
String revisionHash(String content) {
  final bytes = Uint8List.fromList(utf8.encode(content));
  return sha256.convert(bytes).toString();
}

/// Computes a stable fingerprint of a record text for tombstone bookkeeping.
///
/// Normalizes the text first, so a deleted record blocks re-capture of the
/// same content regardless of whitespace, casing, or bullet prefixes.
String memoryTextFingerprint(String text) =>
    revisionHash(normalizeMemoryText(text));

/// Builds a stable fingerprint for a note based on content and level.
///
/// Used for capture-time deduplication. Two notes with the same normalized
/// text at the same level are considered duplicates even if their IDs differ.
String memoryFingerprint(Note note) =>
    '${MemoryLevel.nameOf(note.level)}:${normalizeMemoryText(note.text)}';

/// Reads a single-valued frontmatter field (`key: value`, optional
/// quotes) from record markdown; null when absent. Shared by the recovery
/// and revisit passes — keep the parsing in one place.
String? frontmatterField(String content, String key) {
  final raw = RegExp(
    '^$key:[ \\t]*(\\S+)',
    multiLine: true,
  ).firstMatch(content)?.group(1);
  if (raw == null) return null;
  final value = raw.replaceAll('"', '').replaceAll("'", '');
  return value.isEmpty ? null : value;
}

/// True when a record's content carries the sensitive marker: the
/// first-class frontmatter flag (`sensitive: true`) or the interim
/// `sensitive` tag used by harness versions before the flag existed.
bool isSensitiveContent(String content) {
  if (frontmatterField(content, 'sensitive')?.toLowerCase() == 'true') {
    return true;
  }
  // The interim convention: a free tag `sensitive` (0.2.5 harness).
  final tagsLine = RegExp(
    r'^tags:[ \t]*\[(.*)\]',
    multiLine: true,
  ).firstMatch(content)?.group(1);
  if (tagsLine == null) return false;
  return tagsLine
      .split(',')
      .map((t) => t.trim().replaceAll('"', '').replaceAll("'", ''))
      .any((t) => t.toLowerCase() == 'sensitive');
}

/// Returns [content] with the `sensitive:` frontmatter flag set or removed.
/// Pure string transform, deterministic (same shape as [MemoryClock.withRev]).
String withSensitiveFlag(String content, bool sensitive) {
  final match = RegExp(
    r'^sensitive:[ \t]*\w+[ \t]*$',
    multiLine: true,
  ).firstMatch(content);
  if (!sensitive) {
    if (match == null) return content;
    return content
        .replaceRange(match.start, match.end, '')
        .replaceFirst(RegExp(r'\n\n\n'), '\n\n');
  }
  if (match != null) return content;
  final lines = content.split('\n');
  if (lines.isNotEmpty && lines.first.trim() == '---') {
    lines.insert(1, 'sensitive: true');
    return lines.join('\n');
  }
  return '---\nsensitive: true\n---\n\n$content';
}
