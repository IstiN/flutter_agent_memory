/// Deletion result value type (pure Dart, web-safe).
library;

/// Outcome of a delete operation.
///
/// [deletedIds] lists the record ids that were actually removed; it is empty
/// when nothing matched (delete operations are idempotent).
class MemoryDeleteResult {
  final List<String> deletedIds;

  const MemoryDeleteResult(this.deletedIds);

  /// True when at least one record was removed.
  bool get deleted => deletedIds.isNotEmpty;

  @override
  String toString() => 'MemoryDeleteResult(${deletedIds.join(', ')})';
}
