import 'package:flutter_agent_memory/src/agents/kb_consolidation_agent.dart';
import 'package:flutter_agent_memory/src/llm/llm_message.dart';
import 'package:flutter_agent_memory/src/llm/llm_provider.dart';
import 'package:flutter_agent_memory/src/storage/kb_memory_store.dart';
import 'package:test/test.dart';

class _FakeProvider implements LlmProvider {
  @override
  String get defaultModel => 'fake';

  @override
  Future<String> chat(
    String prompt, {
    String? model,
    void Function()? onCancel,
  }) async {
    return '''
SUMMARY=# Summary

Test memory summary.
SKILL | ID=sk_1 | TITLE=Handle async errors | INSTRUCTION=Use try/catch or Result wrappers. | TAGS=dart;errors
''';
  }

  @override
  Future<String> chatMessages(
    List<LlmMessage> messages, {
    String? model,
    void Function()? onCancel,
  }) async => chat(messages.last.content);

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
  test('produces summary and skills from records', () async {
    final agent = KBConsolidationAgent(_FakeProvider());
    final records = [
      const MemoryRecord(
        entityType: 'note',
        path: 'notes/n_0001.md',
        accessCount: 1,
        importance: 0.8,
      ),
    ];

    final result = await agent.consolidate(records);

    expect(result.summary, isNotEmpty);
    expect(result.skills, hasLength(1));
    expect(result.skills.first.title, 'Handle async errors');
  });
}
