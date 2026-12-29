/// Server-side entry (issue #9): the memory HTTP service.
///
/// Uses `dart:io`; server hosts only (not exported from the main library —
/// the library stays web-safe where it can). The browser-facing client
/// entry is `memory_client.dart`.
library;

export 'src/server/memory_server.dart';
export 'src/server/memory_wire.dart';
