import 'package:flutter_agent_memory/src/agents/kb_analysis_agent.dart';
import 'package:flutter_agent_memory/src/llm/llm_message.dart';
import 'package:flutter_agent_memory/src/llm/llm_provider.dart';
import 'package:flutter_agent_memory/src/models/kb_context.dart';
import 'package:test/test.dart';

class _VisionFakeProvider implements LlmProvider {
  List<LlmMessage>? capturedMessages;

  @override
  String get defaultModel => 'vision-model';

  @override
  Future<String> chat(
    String prompt, {
    String? model,
    void Function()? onCancel,
  }) async => '{"questions":[],"answers":[],"notes":[]}';

  @override
  Future<String> chatMessages(
    List<LlmMessage> messages, {
    String? model,
    void Function()? onCancel,
  }) async {
    capturedMessages = messages;
    return '{"questions":[],"answers":[],"notes":[]}';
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
}

void main() {
  test('sends images when provided', () async {
    final provider = _VisionFakeProvider();
    final agent = KBAnalysisAgent(provider);

    await agent.analyze(
      'Describe the image.',
      KBContext(),
      images: ['data:image/png;base64,abc123'],
    );

    expect(provider.capturedMessages, isNotNull);
    expect(
      provider.capturedMessages!.length,
      1,
    ); // single user message with prompt and images
    final userMessage = provider.capturedMessages!.single;
    expect(userMessage.images, hasLength(1));
  });
}
