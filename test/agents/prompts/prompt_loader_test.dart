import 'dart:io';

import 'package:flutter_agent_memory/src/agents/prompts/embedded_prompts.dart';
import 'package:flutter_agent_memory/src/agents/prompts/prompt_loader.dart';
import 'package:flutter_agent_memory/src/agents/prompts/prompt_loader_default.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  setUp(() {
    PromptLoader.setLoader(null);
  });

  const xmlWithConditional = r'''
<prompt>
<extra_instructions if="extraInstructions">${extraInstructions}</extra_instructions>
</prompt>
''';

  test('loads a real prompt and substitutes variables', () async {
    final prompt = await PromptLoader.load('kb_analysis.xml', {
      'inputText': 'Hello world',
    });

    expect(prompt, contains('Hello world'));
  });

  test('includes conditional block when variable is non-empty', () async {
    PromptLoader.setLoader((_) async => xmlWithConditional);
    final prompt = await PromptLoader.load('test_include.xml', {
      'extraInstructions': 'Be concise.',
    });

    expect(prompt, contains('Be concise.'));
  });

  test('loadSync throws when no cached prompt exists', () {
    expect(
      () => PromptLoader.loadSync('not-cached.xml', {}),
      throwsA(isA<UnsupportedError>()),
    );
  });

  test('loadSync uses cached prompt without hitting loader', () async {
    await PromptLoader.load('kb_analysis.xml', {'inputText': 'x'});
    final prompt = PromptLoader.loadSync('kb_analysis.xml', {'inputText': 'y'});
    expect(prompt, contains('y'));
  });

  test('removes conditional block when variable is empty', () async {
    PromptLoader.setLoader((_) async => xmlWithConditional);
    final prompt = await PromptLoader.load('test_exclude.xml', {
      'extraInstructions': '',
    });

    expect(prompt, isNot(contains('extra_instructions')));
    expect(prompt, isNot(contains('Be concise.')));
  });

  test('setLoader overrides bundled prompts', () async {
    PromptLoader.setLoader((_) async => '<prompt>override</prompt>');
    final prompt = await PromptLoader.load('kb_analysis.xml', {});
    expect(prompt, contains('override'));
  });

  group('embeddedPrompts', () {
    test('matches every XML file in lib/src/agents/prompts/', () {
      final dir = Directory('lib/src/agents/prompts');
      final diskFiles = dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.endsWith('.xml'))
          .toList();

      // One trailing newline (or CRLF line endings) must not fail the
      // byte-level sync check.
      String normalize(String text) =>
          text.replaceAll('\r\n', '\n').trimRight();

      final diskContents = {
        for (final file in diskFiles)
          p.basename(file.path): normalize(file.readAsStringSync()),
      };

      expect(embeddedPrompts.keys.toSet(), equals(diskContents.keys.toSet()));
      for (final entry in diskContents.entries) {
        final embedded = embeddedPrompts[entry.key];
        expect(
          embedded == null ? null : normalize(embedded),
          equals(entry.value),
          reason:
              '${entry.key} in embedded_prompts.dart drifted from '
              'lib/src/agents/prompts/${entry.key}: update the XML source '
              'of truth and mirror it in embedded_prompts.dart',
        );
      }
    });

    test('all bundled prompts load and render cleanly', () async {
      for (final name in embeddedPrompts.keys) {
        final rendered = await PromptLoader.load(name, {
          'inputText': 'sample',
          'entityType': 'topic',
          'entityId': 'dart',
          'entityData': 'notes',
          'existingSummary': 'summary',
          'recordsText': 'records',
          'answersText': 'answers',
          'questionsText': 'questions',
          'query': 'query',
          'itemsText': 'items',
          'maxTags': '5',
          'existingTags': 'dart',
        });
        expect(rendered, isNotEmpty, reason: 'Rendered prompt $name was empty');
      }
    });
  });

  group('loadPromptFromPackageUri', () {
    test(
      'loadPromptFile returns the bundled prompt without calling resolveUri',
      () async {
        final content = await loadPromptFile(
          'kb_analysis.xml',
          resolveUri: (uri) =>
              throw StateError('must not resolve bundled prompt'),
        );
        expect(content, equals(embeddedPrompts['kb_analysis.xml']));
      },
    );

    test('throws StateError for missing non-bundled prompt', () async {
      await expectLater(
        () => loadPromptFile('does_not_exist.xml'),
        throwsStateError,
      );
    });

    test('throws StateError when package URI cannot be resolved', () async {
      await expectLater(
        () => loadPromptFromPackageUri(
          'custom.xml',
          resolveUri: (_) async => null,
        ),
        throwsStateError,
      );
    });

    test('throws StateError when resolveUri throws UnsupportedError', () async {
      await expectLater(
        () => loadPromptFromPackageUri(
          'custom.xml',
          resolveUri: (_) => throw UnsupportedError('AOT'),
        ),
        throwsStateError,
      );
    });

    test(
      'reads custom prompt file when package URI resolves to disk',
      () async {
        final tmp = Directory.systemTemp.createTempSync('fam_prompt_test_');
        addTearDown(() => tmp.deleteSync(recursive: true));
        final file = File(p.join(tmp.path, 'custom.xml'))
          ..writeAsStringSync('<prompt>hello custom</prompt>');

        final content = await loadPromptFromPackageUri(
          'custom.xml',
          resolveUri: (_) async => file.uri,
        );
        expect(content, '<prompt>hello custom</prompt>');
      },
    );
  });
}
