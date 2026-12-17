/// Query/document token normalization for memory search (issue #7, 0.3.0).
///
/// Pure, dependency-free, deterministic: lowercase → punctuation strip →
/// tokenize (letters/digits, mixed RU/EN) → light stemming (RU common
/// endings, EN Porter-lite plurals/suffixes). Conservative on purpose —
/// a stem never shrinks a token below three characters, so short words
/// stay intact.
library;

/// Common Russian endings, longest first so `-ами` wins over `-и`.
const List<String> _ruSuffixes = [
  'ами', 'ями', 'ого', 'его', 'ому', 'ему', 'ыми', 'ими', //
  'ать', 'ить', 'еть', 'уть', 'ешь', 'ишь', 'ует', 'ают', 'яют',
  'ов', 'ев', 'ей', 'ий', 'ый', 'ая', 'ое', 'ые', 'им', 'ым', 'ой',
  'ам', 'ям', 'ах', 'ях', 'ую', 'юю',
  'а', 'я', 'е', 'о', 'у', 'ю', 'ы', 'и', 'ь',
];

/// English Porter-lite suffixes (plural + common inflections).
const List<String> _enSuffixes = ['ies', 'ing', 'ed', 'es', 'ly', 's'];

/// Hard suffixes that must never be stripped even when long enough
/// (avoid mangling names like «Алексей» or «Игорь»).
const Set<String> _ruKeep = {'ей', 'ий', 'ый', 'ой'};

bool _isCyrillic(String token) => RegExp(r'^[а-яё]+$').hasMatch(token);

bool _isLatin(String token) => RegExp(r'^[a-z]+$').hasMatch(token);

/// Stems one lowercase token.
String stemToken(String token) {
  if (token.length <= 3) return token;
  if (_isCyrillic(token)) {
    for (final suffix in _ruSuffixes) {
      if (!token.endsWith(suffix)) continue;
      if (token.length - suffix.length < 3) continue;
      if (_ruKeep.contains(suffix) && token.length - suffix.length < 4) {
        continue;
      }
      return token.substring(0, token.length - suffix.length);
    }
    return token;
  }
  if (_isLatin(token)) {
    for (final suffix in _enSuffixes) {
      if (!token.endsWith(suffix)) continue;
      if (token.length - suffix.length < 3) continue;
      if (suffix == 'ies') {
        return '${token.substring(0, token.length - 3)}y';
      }
      return token.substring(0, token.length - suffix.length);
    }
    return token;
  }
  return token;
}

/// Splits [text] into lowercase word tokens (letters/digits, RU+EN).
List<String> tokenize(String text) {
  final lower = text.toLowerCase().replaceAll('ё', 'е');
  return RegExp(r'[a-zа-я0-9]+')
      .allMatches(lower)
      .map((m) => m.group(0)!)
      .where((t) => t.length > 1)
      .toList();
}

/// Tokenizes then stems — the searchable form of a document or query.
List<String> normalizeToTokens(String text) =>
    tokenize(text).map(stemToken).toList();
