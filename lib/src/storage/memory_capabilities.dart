/// Feature flags for capability detection: harness code can compile
/// against an older package and degrade gracefully when a feature is
/// missing (e.g. `if (MemoryCapabilities.writeResults) ...`).
class MemoryCapabilities {
  static const bool writeResults = true; // MemoryWriteResult + remember*
  static const bool sensitive = true; // sensitive flag + list filter
  static const bool preview = true; // dry-run writes (previewNote)
  static const bool merge = true; // mergeRecords
  static const bool findDuplicate = true; // findDuplicate(text)

  // 0.3.0 retrieval surface.
  static const bool search = true; // store.search(...) / MemorySearch
  static const bool aliases = true; // MemoryAliases (local, no LLM)

  // 0.4.0 embeddings + HTTP service surface.
  static const bool embeddings = true; // MemoryEmbeddingProvider/Index/Hybrid
  static const bool server = true; // MemoryServer (HTTP memory service)
  static const bool httpClient = true; // MemoryHttpClient + MemoryClientConfig

  /// The PACKAGE version these capabilities describe (kept in lockstep
  /// with pubspec.yaml — a test enforces the match, so a release can
  /// never ship a stale capability version again).
  static const String version = '0.4.1';
}
