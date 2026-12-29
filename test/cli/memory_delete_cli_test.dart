import 'package:args/args.dart';
import 'package:test/test.dart';

import 'package:flutter_agent_memory/flutter_agent_memory.dart';

/// Issue #5: the `memory delete` parser must declare every option its
/// handler reads (`--text`, `--type`, `--no-graph`) and `--id` must be
/// optional (the handler requires exactly one of --id / --text).
void main() {
  ArgParser deleteParser() {
    final memory = agentMemoryCommands.firstWhere((c) => c.name == 'memory');
    final delete = memory.subcommands.firstWhere((c) => c.name == 'delete');
    return delete.buildParser();
  }

  test('memory delete accepts --id alone', () {
    final args = deleteParser().parse(['--id', 'n_0001_abcd']);
    expect(args['id'], 'n_0001_abcd');
    expect(args['text'], isNull);
    expect(args['no-graph'], isFalse);
  });

  test('memory delete accepts --text, --type and --no-graph', () {
    final args = deleteParser().parse([
      '--text',
      'some fact',
      '--type',
      'note',
      '--no-graph',
    ]);
    expect(args['text'], 'some fact');
    expect(args['type'], 'note');
    expect(args['no-graph'], isTrue);
    expect(args['id'], isNull);
  });

  test('memory delete stays parseable without any identification flag '
      '(the handler reports the error)', () {
    expect(() => deleteParser().parse([]), returnsNormally);
  });
}
