import 'dart:io';
import 'dart:isolate';

import 'package:meta/meta.dart';

import 'embedded_prompts.dart';

/// Default VM prompt loader.
///
/// Returns bundled prompts from [embeddedPrompts] so standalone AOT binaries
/// (e.g. `dart compile exe`, `dart install`) work without
/// `Isolate.resolvePackageUri`. Falls back to resolving custom prompt files
/// under `package:flutter_agent_memory/src/agents/prompts/` on disk.
///
/// [resolveUri] is a test seam for the `package:` URI lookup. It is never
/// called for bundled prompts.
Future<String> loadPromptFile(
  String name, {
  Future<Uri?> Function(Uri packageUri) resolveUri = Isolate.resolvePackageUri,
}) async {
  final embedded = embeddedPrompts[name];
  if (embedded != null) {
    return embedded;
  }
  return loadPromptFromPackageUri(name, resolveUri: resolveUri);
}

/// Resolves a non-bundled prompt file via `package:` URI lookup.
@visibleForTesting
Future<String> loadPromptFromPackageUri(
  String name, {
  Future<Uri?> Function(Uri packageUri) resolveUri = Isolate.resolvePackageUri,
}) async {
  final packageUri = Uri.parse(
    'package:flutter_agent_memory/src/agents/prompts/$name',
  );
  final resolved = await _tryResolvePackageUri(packageUri, resolveUri);
  if (resolved == null) {
    throw StateError('Could not resolve prompt asset: $packageUri');
  }
  final file = File.fromUri(resolved);
  if (!file.existsSync()) {
    throw StateError('Prompt file not found: ${file.path}');
  }
  return file.readAsString();
}

Future<Uri?> _tryResolvePackageUri(
  Uri packageUri,
  Future<Uri?> Function(Uri) resolveUri,
) async {
  try {
    return await resolveUri(packageUri);
  } on UnsupportedError {
    return null;
  }
}
