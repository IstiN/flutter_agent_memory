import 'embedded_prompts.dart';

/// Default prompt loader for non-VM platforms (e.g. web).
///
/// Returns bundled prompts from [embeddedPrompts]. For custom prompts, use
/// [PromptLoader.setLoader] to inject a host-provided loader (e.g. Flutter
/// `rootBundle`) before calling any agent.
Future<String> loadPromptFile(String name) async {
  final embedded = embeddedPrompts[name];
  if (embedded != null) {
    return embedded;
  }
  throw UnsupportedError(
    'Default prompt loader is not available on web for custom prompt "$name". '
    'Call PromptLoader.setLoader(...) at startup.',
  );
}
