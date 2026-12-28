import 'package:tasukami_git/merge.dart';
import 'package:test/test.dart';

void main() {
  void check(
    String reason, {
    required String base,
    required String ours,
    required String theirs,
    required String expected,
  }) {
    String text(String tasks) =>
        tasks.isEmpty ? '' : '${tasks.split(' ').join('\n')}\n';
    test(reason, () {
      expect(
        mergeTasks(base: text(base), ours: text(ours), theirs: text(theirs)),
        text(expected),
      );
    });
  }

  check(
    'added on both sides',
    base: 'a b',
    ours: 'a b c',
    theirs: 'a b d',
    expected: 'a b d c',
  );
  check(
    'added the same',
    base: 'a',
    ours: 'a b',
    theirs: 'a b',
    expected: 'a b',
  );
  check(
    'removed on different sides',
    base: 'a b c',
    ours: 'b c',
    theirs: 'a b',
    expected: 'b',
  );
  check(
    'changed on different sides',
    base: 'a b c',
    ours: 'A b c',
    theirs: 'a b C',
    expected: 'A b C',
  );
  check(
    'changed task stays in its place',
    base: 'a b c',
    ours: 'a b c d',
    theirs: 'a B c',
    expected: 'a B c d',
  );
  check(
    'changed differently',
    base: 'a b c',
    ours: 'a B c',
    theirs: 'a β c',
    expected: 'a β B c',
  );
  check(
    'changed and removed',
    base: 'a b c',
    ours: 'a c',
    theirs: 'a B c',
    expected: 'a B c',
  );
  check(
    'removed everything',
    base: 'a b',
    ours: '',
    theirs: 'a b c',
    expected: 'c',
  );
  check(
    'one of identical tasks is removed',
    base: 'a a a',
    ours: 'a a',
    theirs: 'a a a b',
    expected: 'a a b',
  );
  check(
    'identical task is added',
    base: 'a',
    ours: 'a a',
    theirs: 'a b',
    expected: 'a b a',
  );
  check(
    'no common version',
    base: '',
    ours: 'a b',
    theirs: 'b c',
    expected: 'a b c',
  );
  check(
    'sorted by another program',
    base: 'a b c',
    ours: 'c b a',
    theirs: 'a b c d',
    expected: 'c b a d',
  );

  test('keeps empty lines and line breaks of ours', () {
    expect(
      mergeTasks(base: 'a\nb', ours: 'a\r\n\r\nb', theirs: 'a\n\n\nb\nc'),
      'a\r\n\r\nb\r\nc\r\n',
    );
  });
}
