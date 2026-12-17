/// Feature flags for capability detection: harness code can compile
/// against an older package and degrade gracefully when a feature is
/// missing (e.g. `if (MemoryCapabilities.writeResults) ...`).
class MemoryCapabilities {
  static const bool writeResults = true; // MemoryWriteResult + remember*
  static const bool sensitive = true; // sensitive flag + list filter
  static const bool preview = true; // dry-run writes (previewNote)
  static const bool merge = true; // mergeRecords
  static const bool findDuplicate = true; // findDuplicate(text)

  /// The contract version these capabilities describe.
  static const String version = '0.2.6';
}
