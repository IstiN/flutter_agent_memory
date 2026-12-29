/// Web-safe client entry (issue #9): HTTP memory client + config contract.
///
/// Runs in the CLI, AOT binaries, Flutter apps and the browser (no
/// `dart:io`). The server-side entry lives in `memory_server.dart`.
library;

export 'src/client/memory_client_config.dart';
export 'src/client/memory_http_client.dart';
export 'src/search/memory_search_hit.dart';
export 'src/server/memory_wire.dart';
export 'src/storage/kb_memory_record.dart';
export 'src/storage/memory_delete_result.dart';
export 'src/storage/memory_write_result.dart';
