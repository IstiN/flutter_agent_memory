/// Local alias hook for memory search (issue #7, 0.3.0).
///
/// Maps surface words/phrases to canonical search tokens WITHOUT any LLM:
/// the owner's «как меня зовут» must reach a note that says «Владимир —
/// это моё имя». Expansion is symmetric (applied to both the query and
/// the stored text) so the same table closes both directions; the closure
/// is computed once per call (aliases of aliases are followed, bounded).
library;

import 'memory_text_normalizer.dart';

/// A deterministic, configurable alias table.
class MemoryAliases {
  /// Word-level expansions: surface token → canonical tokens.
  final Map<String, Set<String>> words;

  /// Phrase-level expansions: normalized phrase (tokenized, space-joined)
  /// → canonical tokens appended to the query before scoring.
  final Map<String, List<String>> phrases;

  const MemoryAliases({
    this.words = defaultWords,
    this.phrases = defaultPhrases,
  });

  /// Empty table: normalization and stemming only, no synonyms.
  static const MemoryAliases none = MemoryAliases(words: {}, phrases: {});

  /// Default table — intentionally small and explicit; extend per project.
  static const Map<String, Set<String>> defaultWords = {
    // Russian ↔ concept "name".
    'зовут': {'имя', 'name', 'называют'},
    'зовется': {'имя', 'name'},
    'имя': {'name'},
    'name': {'имя'},
    // Owner-facing forms.
    'кто': {'name'},
    'who': {'name'},
  };

  static const Map<String, List<String>> defaultPhrases = {
    'как меня зовут': ['имя', 'name'],
    'как зовут': ['имя', 'name'],
    'мое имя': ['имя', 'name'],
    'what is my name': ['name', 'имя'],
    'whats my name': ['name', 'имя'],
    'who am i': ['name', 'имя'],
    'my name is': ['name', 'имя'],
  };

  /// Expands [tokens] with the table closure: every token gets its
  /// canonical forms, and those get theirs (bounded by [depth]).
  List<String> expandTokens(List<String> tokens, {int depth = 3}) {
    final result = <String>{...tokens};
    var frontier = <String>{...tokens};
    for (var i = 0; i < depth && frontier.isNotEmpty; i++) {
      final next = <String>{};
      for (final token in frontier) {
        for (final canonical in words[token] ?? const <String>{}) {
          if (result.add(canonical)) next.add(canonical);
        }
      }
      frontier = next;
    }
    return result.toList();
  }

  /// Canonical tokens contributed by phrase matches in the raw query.
  List<String> phraseTokens(String query) {
    final normalized = normalizeToTokens(query).join(' ');
    final extra = <String>[];
    for (final entry in phrases.entries) {
      final phrase = normalizeToTokens(entry.key).join(' ');
      if (phrase.isEmpty) continue;
      if (normalized.contains(phrase)) extra.addAll(entry.value);
    }
    return extra;
  }
}
