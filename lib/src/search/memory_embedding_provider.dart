/// Optional embedding provider contract for memory search (POC, issue #8).
///
/// The package stays thin by default: lexical BM25 search works with no
/// dependency and no model. An embedding provider is an *opt-in custom*
/// piece — the host (CLI, Flutter app, test) supplies an implementation,
/// e.g. a local EmbeddingGemma 2 runtime.
///
/// A provider owns its input formatting (task prefixes, title/text
/// wrappers) and its model lifecycle; the package only stores vectors and
/// fuses ranks.
library;

/// Contract for a text-embedding backend.
abstract class MemoryEmbeddingProvider {
  /// Stable id of the model + pipeline (weights, prefixes, dimension).
  /// It is the cache namespace: switching models re-indexes, never mixes
  /// vector spaces.
  String get id;

  /// Vector length the [embedDocument]/[embedQuery] calls return.
  int get dimension;

  /// Embeds a stored memory text (document role).
  Future<List<double>> embedDocument(String text);

  /// Embeds a user query (query role).
  Future<List<double>> embedQuery(String query);

  /// Releases the model/engine; called when the index is closed.
  Future<void> close();
}
