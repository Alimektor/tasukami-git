import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:tasukami_core/tasukami_core.dart';
import 'package:tasukami_git/src/git.dart';
import 'package:tasukami_git/src/git_backend.dart';

/// Uses the `git` program with settings and SSH keys of the user.
class ProgramBackend implements GitBackend {
  static const String _remote = 'origin';

  final Git _program;

  /// [timeout] is for one command. [environment] is added to variables of the
  /// current process.
  ProgramBackend({
    Duration timeout = const Duration(minutes: 1),
    Map<String, String> environment = const {},
  }) : _program = Git(timeout, environment: environment);

  @override
  Future<String?> rootOf(String directory) async {
    const arguments = ['rev-parse', '--show-toplevel'];
    final result = await _run(directory, arguments);
    if (result.exitCode == 0) {
      return Directory(result.output.trim()).resolveSymbolicLinks();
    }
    // There can be a repository that Git refuses to use, for example because of
    // its owner. It must not look like a missing one.
    if (result.error.contains('not a git repository')) return null;
    throw Git.failure(arguments.first, result);
  }

  @override
  Future<String?> headOf(String root) => _commitOf(root, 'HEAD');

  @override
  Future<String?> branchOf(String root) =>
      _find(root, ['symbolic-ref', '--quiet', '--short', 'HEAD']);

  @override
  Future<String?> upstreamOf(String root) => _commitOf(root, '@{upstream}');

  @override
  Future<String?> receivedCommit(String root, String branch) =>
      _commitOf(root, 'refs/remotes/$_remote/$branch');

  @override
  Future<List<String>> conflictsOf(String root) async {
    final unmerged = _names(
      await _git(root, ['diff', '--name-only', '--diff-filter=U', '-z']),
    );
    if (unmerged.isNotEmpty) return unmerged;
    for (final name in ['MERGE_HEAD', 'rebase-merge', 'rebase-apply']) {
      if (await FileSystemEntity.type(await _pathOf(root, name)) !=
          FileSystemEntityType.notFound) {
        throw SyncException('Finish the merge or the rebase in $root first');
      }
    }
    return const [];
  }

  @override
  Future<bool> hasChanges(String root, Iterable<String> names) async =>
      (await _git(root, ['status', '--porcelain', '--', ...names])).isNotEmpty;

  @override
  Future<(int, int)> compare(String root, String first, String second) async {
    final output = await _git(root, [
      'rev-list',
      '--left-right',
      '--count',
      '$first...$second',
    ]);
    final counts = output.trim().split(RegExp(r'\s+'));
    return (int.parse(counts[0]), int.parse(counts[1]));
  }

  @override
  Future<String?> mergeBaseOf(String root, String first, String second) =>
      _find(root, ['merge-base', first, second]);

  @override
  Future<Set<String>> changedFiles(
    String root,
    String base,
    String head,
  ) async => _names(
    await _git(root, [
      'log',
      '--format=',
      '--name-only',
      '-m',
      '-z',
      '$base..$head',
    ]),
  ).toSet();

  @override
  Future<List<String>> filesOf(String root, String commit) async => _names(
    await _git(root, [
      'ls-tree',
      '-r',
      '--name-only',
      '--full-tree',
      '-z',
      commit,
    ]),
  );

  @override
  Future<String?> read(String root, String commit, String name) async {
    final names = await _git(root, [
      'ls-tree',
      '--name-only',
      '--full-tree',
      '-z',
      commit,
      '--',
      name,
    ]);
    if (names.isEmpty) return null;
    try {
      return await _program.output(root, [
        'show',
        '$commit:$name',
      ], isStrict: true);
    } on FormatException catch (error) {
      throw SyncException('$name is not in UTF-8', cause: error.message);
    }
  }

  @override
  Future<String> createCommit(
    String root, {
    required String? parent,
    required Map<String, String> files,
    required String message,
  }) => withIndex((index) async {
    if (parent != null) await _git(root, ['read-tree', parent], index: index);
    for (final MapEntry(key: name, value: text) in files.entries) {
      final hash = await _git(root, [
        'hash-object',
        '-w',
        '--stdin',
        '--path=$name',
      ], input: text);
      await _git(root, [
        'update-index',
        '--add',
        '--cacheinfo',
        '100644,${hash.trim()},$name',
      ], index: index);
    }
    final tree = (await _git(root, ['write-tree'], index: index)).trim();
    if (parent != null) {
      final parentTree = await _git(root, ['rev-parse', '$parent^{tree}']);
      if (tree == parentTree.trim()) return parent;
    }
    final commit = await _git(root, [
      'commit-tree',
      tree,
      if (parent != null) ...['-p', parent],
      '-m',
      message,
    ]);
    return commit.trim();
  });

  @override
  Future<void> checkUpdate(
    String root, {
    required String from,
    required String to,
    required Set<String> names,
  }) => withIndex((index) async {
    final current = File(await _pathOf(root, 'index'));
    if (await current.exists()) await current.copy(index);
    await _run(root, ['update-index', '-q', '--refresh'], index: index);
    await _stage(root, to, names, index: index);
    final arguments = ['read-tree', '-n', '-m', '-u', from, to];
    final result = await _run(root, arguments, index: index);
    if (result.exitCode != 0) {
      throw SyncException(
        'Commit or remove changes of other files in $root first',
        cause: result.error.trim(),
      );
    }
  });

  @override
  Future<void> update(
    String root, {
    required String from,
    required String to,
    required Set<String> names,
  }) async {
    await _run(root, ['update-index', '-q', '--refresh']);
    await _stage(root, to, names);
    await _git(root, ['read-tree', '-m', '-u', from, to]);
    await _git(root, [
      'update-ref',
      '-m',
      'tasukami: synchronize',
      'HEAD',
      to,
      from,
    ]);
    await _run(root, ['update-index', '-q', '--refresh']);
  }

  /// Puts files from [commit] to the index.
  Future<void> _stage(
    String root,
    String commit,
    Set<String> names, {
    String? index,
  }) async {
    if (names.isEmpty) return; // Otherwise Git takes all files.
    final entries = await _git(root, [
      'ls-tree',
      '--full-tree',
      '-z',
      commit,
      '--',
      ...names,
    ]);
    await _git(
      root,
      ['update-index', '-z', '--index-info'],
      index: index,
      input: entries,
    );
  }

  @override
  Future<void> fetch(String root) async {
    await _git(root, [
      'fetch',
      '--quiet',
      if (await upstreamOf(root) == null) _remote,
    ]);
  }

  // Does not depend on "push.default", because the names can be different.
  @override
  Future<void> push(String root, String commit, {String? branch}) async {
    var remote = _remote;
    var target = 'refs/heads/$branch';
    if (branch == null) {
      final current = (await _git(root, ['symbolic-ref', 'HEAD'])).trim();
      final upstream = await _git(root, [
        'for-each-ref',
        '--format=%(upstream:remotename) %(upstream:remoteref)',
        current,
      ]);
      [remote, target] = upstream.trim().split(' ');
    }
    await _git(root, ['push', '--quiet', remote, '$commit:$target']);
  }

  @override
  Future<bool> hasAuthor(String directory) async =>
      await _find(directory, ['var', 'GIT_COMMITTER_IDENT']) != null;

  @override
  Future<void> setAuthor(String root, GitAuthor author) async {
    await _git(root, ['config', 'user.name', author.name]);
    await _git(root, ['config', 'user.email', author.email]);
  }

  @override
  Future<String?> addressOf(String root) =>
      _find(root, ['config', '--get', 'remote.$_remote.url']);

  @override
  Future<void> addRemote(String root, String address) =>
      _git(root, ['remote', 'add', _remote, address]);

  @override
  Future<void> removeRemote(String root) =>
      _git(root, ['remote', 'remove', _remote]);

  @override
  Future<GitBranches> branchesOf(String directory, String address) async {
    final output = await _git(directory, [
      'ls-remote',
      '--symref',
      address,
      'HEAD',
      'refs/heads/*',
    ]);
    const prefix = 'refs/heads/';
    String? main;
    final commits = <String, String>{};
    for (final line in output.split('\n')) {
      final [value, ...rest] = line.split('\t');
      if (rest.isEmpty) continue;
      if (value.startsWith('ref: $prefix') && rest.first == 'HEAD') {
        main = value.substring('ref: $prefix'.length);
      } else if (rest.first.startsWith(prefix)) {
        commits[rest.first.substring(prefix.length)] = value;
      }
    }
    return (main: main, commits: commits);
  }

  @override
  Future<T> withRemote<T>(
    String address,
    String branch,
    Future<T> Function(String root, String commit) action,
  ) => withTemporaryDirectory((path) async {
    await _git(path, ['init', '--quiet', '--bare']);
    await _git(path, [
      'fetch',
      '--quiet',
      '--depth=1',
      address,
      'refs/heads/$branch',
    ]);
    return action(path, 'FETCH_HEAD');
  });

  @override
  Future<void> create(String directory, String branch) =>
      _git(directory, ['init', '--quiet', '--initial-branch=$branch']);

  @override
  Future<bool> isIndexEmpty(String root) async =>
      (await _git(root, ['ls-files'])).isEmpty;

  @override
  Future<void> start(String root, String branch, String commit) async {
    final head = 'refs/heads/$branch';
    await _git(root, ['read-tree', commit]);
    await _git(root, ['update-ref', head, commit]);
    await _git(root, ['symbolic-ref', 'HEAD', head]);
    final missing = await _git(root, ['ls-files', '--deleted', '-z']);
    await _git(root, ['checkout-index', '-z', '--stdin'], input: missing);
    await _run(root, ['update-index', '-q', '--refresh']);
  }

  @override
  Future<void> setUpstream(String root, String branch) =>
      _git(root, ['branch', '--quiet', '--set-upstream-to=$_remote/$branch']);

  @override
  Future<String> excludePathOf(String root) => _pathOf(root, 'info/exclude');

  /// Returns the path to a file of Git itself.
  Future<String> _pathOf(String root, String name) async {
    final path = await _git(root, ['rev-parse', '--git-path', name]);
    return p.join(root, path.trim());
  }

  Future<String?> _commitOf(String root, String name) =>
      _find(root, ['rev-parse', '--verify', '--quiet', '$name^{commit}']);

  static List<String> _names(String output) => [
    for (final name in output.split('\x00'))
      if (name.isNotEmpty) name,
  ];

  /// Returns the output, or `null` if the command failed.
  Future<String?> _find(String directory, List<String> arguments) async {
    final result = await _run(directory, arguments);
    return result.exitCode == 0 ? result.output.trim() : null;
  }

  Future<String> _git(
    String directory,
    List<String> arguments, {
    String? index,
    String input = '',
  }) => _program.output(directory, arguments, index: index, input: input);

  Future<GitResult> _run(
    String directory,
    List<String> arguments, {
    String? index,
  }) => _program.run(directory, arguments, index: index);
}
