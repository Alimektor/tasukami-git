/// Checks for implementations of `GitBackend`, for tests of applications.
///
/// They need the `git` program, but not a package for tests.
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:tasukami_core/tasukami_core.dart';
import 'package:tasukami_git/src/git_backend.dart';

/// One check. It throws a [StateError] if [GitBackend] does something else than
/// its description says.
typedef GitBackendCheck = Future<void> Function(GitBackend backend);

/// Checks by their names: what is different in the `git` program and libraries,
/// mostly errors, because a wrong answer instead of an error damages files.
///
/// ```dart
/// gitBackendChecks.forEach(
///   (name, check) => test(name, () => check(MyBackend())),
/// );
/// ```
final Map<String, GitBackendCheck> gitBackendChecks = Map.unmodifiable({
  'finds a repository': (backend) => _run((files) async {
    final plain = files.create('plain');
    _expect(await backend.rootOf(plain), null, 'without a repository');
    final root = files.repository('mine');
    final inner = Directory(p.join(root, 'a'))..createSync();
    _expect(await backend.rootOf(inner.path), root, 'from its directory');
  }),
  'a repository with a damaged config is not a missing one': (backend) =>
      _run((files) async {
        final root = files.repository('mine');
        File(p.join(root, '.git', 'config')).writeAsStringSync('[core\n');
        await _expectError(() => backend.rootOf(root), 'rootOf');
      }),
  'returns null for what is missing': (backend) => _run((files) async {
    final root = files.repository('mine');
    _expect(await backend.headOf(root), null, 'headOf');
    _expect(await backend.branchOf(root), 'main', 'branchOf');
    _expect(await backend.upstreamOf(root), null, 'upstreamOf');
    _expect(await backend.addressOf(root), null, 'addressOf');
    _expect(await backend.receivedCommit(root, 'main'), null, 'received');
    _expect(await backend.isIndexEmpty(root), true, 'isIndexEmpty');
    final commit = files.commit(root, {'a': utf8.encode('1')});
    _expect(await backend.headOf(root), commit, 'headOf');
    _expect(await backend.read(root, commit, 'b'), null, 'read');
    _expect(await backend.isIndexEmpty(root), false, 'isIndexEmpty');
  }),
  'fails with a commit that does not exist': (backend) => _run((files) async {
    final root = files.repository('mine');
    final commit = files.commit(root, {'a': utf8.encode('1')});
    final missing = '1' * 40;
    await _expectError(() => backend.read(root, missing, 'a'), 'read');
    await _expectError(() => backend.filesOf(root, missing), 'filesOf');
    await _expectError(() => backend.compare(root, commit, missing), 'compare');
    await _expectError(
      () => backend.createCommit(
        root,
        parent: missing,
        files: const {'a': '2'},
        message: 'Test',
      ),
      'createCommit',
    );
  }),
  'does not replace bytes that are not in UTF-8': (backend) =>
      _run((files) async {
        final root = files.repository('mine');
        final commit = files.commit(root, const {
          'a': [0xC4, 0xEE, 0x0A],
        });
        await _expectError(() => backend.read(root, commit, 'a'), 'read');
      }),
  'writes the whole text': (backend) => _run((files) async {
    final root = files.repository('mine');
    final parent = files.commit(root, {'a': utf8.encode('1')});
    const text = 'Купить молоко 🐈\n';
    final commit = await backend.createCommit(
      root,
      parent: parent,
      files: const {'папка/задачи': text},
      message: 'Test',
    );
    _expect(await backend.read(root, commit, 'папка/задачи'), text, 'text');
    _expect(await backend.read(root, commit, 'a'), '1', 'another file');
    _expect(await backend.headOf(root), parent, 'the branch');
    final same = await backend.createCommit(
      root,
      parent: commit,
      files: const {'папка/задачи': text},
      message: 'Test',
    );
    _expect(same, commit, 'a commit without changes');
  }),
  'does not continue a merge of the user': (backend) => _run((files) async {
    final root = files.repository('mine');
    files
      ..commit(root, {'a': utf8.encode('1\n')})
      ..git(root, ['checkout', '--quiet', '-b', 'other'])
      ..commit(root, {'a': utf8.encode('2\n')})
      ..git(root, ['checkout', '--quiet', 'main'])
      ..commit(root, {'a': utf8.encode('3\n')})
      ..git(root, ['merge', 'other'], canFail: true);
    final conflicts = await backend.conflictsOf(root);
    _expect(conflicts.join(', '), 'a', 'conflicts');
    files.git(root, ['add', '.']);
    await _expectError(() => backend.conflictsOf(root), 'conflictsOf');
  }),
  'does not replace commits of another device': (backend) => _run((
    files,
  ) async {
    final remote = files.repository('remote.git', isBare: true);
    final root = files.repository('mine');
    final first = files.commit(root, {'a': utf8.encode('1')});
    await backend.addRemote(root, remote);
    await backend.push(root, first, branch: 'main');
    final sent = files.commit(root, {'a': utf8.encode('2')});
    await backend.push(root, sent, branch: 'main');
    files.git(root, ['reset', '--quiet', '--hard', first]);
    final other = files.commit(root, {'a': utf8.encode('3')});
    await _expectError(() => backend.push(root, other, branch: 'main'), 'push');
    _expect(files.git(remote, ['rev-parse', 'main']), sent, 'the server');
  }),
  'explains that there is no remote repository': (backend) => _run((
    files,
  ) async {
    final root = files.repository('mine');
    final missing = p.join(p.dirname(root), 'missing.git');
    await _expectError(() => backend.branchesOf(root, missing), 'branchesOf');
    await _expectError(
      () => backend.withRemote(missing, 'main', (root, commit) async => commit),
      'withRemote',
    );
    await backend.addRemote(root, missing);
    await _expectError(() => backend.fetch(root), 'fetch');
  }),
  'does not lose changes of other files': (backend) => _run((files) async {
    final root = files.repository('mine');
    final from = files.commit(root, {'a': utf8.encode('1')});
    final to = files.commit(root, {'a': utf8.encode('2')});
    files.git(root, ['reset', '--quiet', '--hard', from]);
    await backend.checkUpdate(
      root,
      from: from,
      to: to,
      names: const <String>{},
    );
    final file = File(p.join(root, 'a'))..writeAsStringSync('mine');
    await _expectError(
      () => backend.checkUpdate(
        root,
        from: from,
        to: to,
        names: const <String>{},
      ),
      'checkUpdate',
    );
    _expect(file.readAsStringSync(), 'mine', 'the file');
    _expect(await backend.headOf(root), from, 'the branch');
  }),
});

Future<void> _run(Future<void> Function(_Files files) check) async {
  final directory = await Directory.systemTemp.createTemp('tasukami_check_');
  try {
    await check(_Files(await directory.resolveSymbolicLinks()));
  } finally {
    await directory.delete(recursive: true);
  }
}

void _expect(Object? actual, Object? expected, String what) {
  if (actual != expected) {
    throw StateError('Expected $expected, but got $actual: $what');
  }
}

Future<void> _expectError(Future<Object?> Function() call, String what) async {
  final Object? result;
  try {
    result = await call();
  } on SyncException {
    return;
  }
  throw StateError('Expected a SyncException, but got $result: $what');
}

/// Repositories in a temporary directory.
class _Files {
  final String _path;

  const _Files(this._path);

  String create(String name) =>
      (Directory(p.join(_path, name))..createSync()).path;

  String repository(String name, {bool isBare = false}) {
    final root = create(name);
    git(root, ['init', '--quiet', '-b', 'main', if (isBare) '--bare']);
    git(root, ['config', 'user.name', 'Test']);
    git(root, ['config', 'user.email', 'test@example.com']);
    git(root, ['config', 'commit.gpgSign', 'false']);
    git(root, ['config', 'core.autocrlf', 'false']);
    return root;
  }

  /// Writes files, commits them and returns the commit.
  String commit(String root, Map<String, List<int>> files) {
    files.forEach((name, bytes) {
      File(p.join(root, name)).writeAsBytesSync(bytes);
    });
    git(root, ['add', '.']);
    git(root, ['commit', '--quiet', '-m', 'Test']);
    return git(root, ['rev-parse', 'HEAD']);
  }

  String git(String root, List<String> arguments, {bool canFail = false}) {
    final result = Process.runSync('git', arguments, workingDirectory: root);
    if (result.exitCode != 0 && !canFail) {
      throw StateError('git ${arguments.join(' ')}: ${result.stderr}');
    }
    return '${result.stdout}'.trim();
  }
}
