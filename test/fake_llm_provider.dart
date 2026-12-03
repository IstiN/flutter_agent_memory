import 'package:flutter_agent_memory/src/llm/llm_message.dart';
import 'package:flutter_agent_memory/src/llm/llm_provider.dart';

/// A fake LLM provider for tests that returns pre-programmed responses.
class FakeLlmProvider implements LlmProvider {
  final Map<String, String> _responses;

  FakeLlmProvider(this._responses);

  @override
  String get defaultModel => 'fake-model';

  @override
  Future<String> chat(
    String prompt, {
    String? model,
    void Function()? onCancel,
  }) async {
    return _match(prompt);
  }

  @override
  Future<String> chatMessages(
    List<LlmMessage> messages, {
    String? model,
    void Function()? onCancel,
  }) async {
    return _match(messages.map((m) => m.content).join('\n'));
  }

  @override
  Stream<String> chatStream(
    String prompt, {
    String? model,
    void Function()? onCancel,
  }) async* {
    yield await chat(prompt, model: model, onCancel: onCancel);
  }

  @override
  Stream<String> chatMessagesStream(
    List<LlmMessage> messages, {
    String? model,
    void Function()? onCancel,
  }) async* {
    yield await chatMessages(messages, model: model, onCancel: onCancel);
  }

  @override
  Future<void> cancel() async {}

  String _match(String prompt) {
    for (final entry in _responses.entries) {
      if (entry.key.isEmpty || prompt.contains(entry.key)) return entry.value;
    }
    return _responses.values.isNotEmpty
        ? _responses.values.first
        : 'TYPE=Q | ID=q_1 | AUTHOR= | DATE= | AREA=general | TOPICS= | TAGS= | ANSWERED_BY= | LINKS= | START=full | END=full';
  }
}
