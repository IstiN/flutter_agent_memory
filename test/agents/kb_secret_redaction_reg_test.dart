import 'dart:io';

import 'package:flutter_agent_memory/flutter_agent_memory.dart';
import 'package:test/test.dart';

import '../fake_llm_provider.dart';

/// GOAL #2607 item 4 (AC6): redaction on the write path — the byte-scan
/// REGression test. A note containing credential-shaped text must hit the
/// store WITHOUT the secret bytes anywhere in the persisted files.
void main() {
  late Directory tmp;
  late KBMemoryStore store;

  // Fake tokens assembled from parts: the file never carries a literal
  // matching a real token shape (GitHub push protection scans raw
  // bytes), while the concatenated runtime value has the exact shape
  // the redactor must catch.
  const fakeGithubToken =
      'ghp_' + 'ABCDEFGHJKLMNPQRSTUV' + 'WXYZ0123456789abcd';
  const fakeAnthropicKey =
      'sk-ant-' + 'api03-' + 'AAAAbbbbCCCCdddd' + 'EEEEffffGGGG';
  const fakeSlackToken =
      'xox' + 'b-' + '1234567890' + '-' + 'abcdefghijklmnop';
  const fakeGoogleKey =
      'AI' + 'za' + 'SyA' + '111111111111' + 'A' + 'BBBBBBBBBBBBBBBBBBBB';

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('kb_redact_');
    store = KBMemoryStore.file(
      tmp.path,
      provider: FakeLlmProvider(const {}),
      source: 'test',
    );
  });

  tearDown(() async {
    if (tmp.existsSync()) await tmp.delete(recursive: true);
  });

  group('KBSecretRedactionAgent patterns', () {
    test('provider token shapes are covered', () {
      expect(
        KBSecretRedactionAgent.redact('token $fakeGithubToken in text'),
        isNot(contains(fakeGithubToken)),
      );
      expect(
        KBSecretRedactionAgent.redact('key $fakeAnthropicKey'),
        isNot(contains(fakeAnthropicKey)),
      );
      expect(
        KBSecretRedactionAgent.redact('slack $fakeSlackToken'),
        isNot(contains('xoxb-1234567890')),
      );
      expect(
        KBSecretRedactionAgent.redact('google $fakeGoogleKey'),
        isNot(contains('AIzaSyA1234567890')),
      );
      expect(
        KBSecretRedactionAgent.redact(
          'fine-grained github_pat_Abcd1234EFGH5678ijkl',
        ),
        isNot(contains('github_pat_Abcd1234EFGH5678')),
      );
      expect(
        KBSecretRedactionAgent.redact('password: hunter2secret'),
        contains(KBSecretRedactionAgent.redacted),
      );
    });

    test(
      'REG: the persisted store files never contain the secret bytes',
      () async {
        await store.addNote(
          text: 'Deploy failed; token was $fakeGithubToken (rotated).',
        );
        // Byte-scan every file under the store directory.
        final found = <String>[];
        for (final entity in Directory(
          tmp.path,
        ).listSync(recursive: true).whereType<File>()) {
          final content = entity.readAsStringSync();
          if (content.contains(fakeGithubToken)) found.add(entity.path);
        }
        expect(found, isEmpty, reason: 'secret bytes persisted in $found');
        // The note itself survived, redacted.
        final records = await store.list();
        expect(records, hasLength(1));
        final noteText = records.single.note?.text ?? '';
        expect(noteText, contains('Deploy failed'));
      },
    );
  });
}
