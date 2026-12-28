import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:tasukami_core/tasukami_core_io.dart';
import 'package:tasukami_git/src/merge_tasks.dart';

/// Synchronizes files with tasks using the `git` program and its settings.
///
/// The repository must already exist, and its current branch must have an
/// upstream. It is better to have a separate repository for tasks.
///
/// Files with tasks are merged in memory with [mergeTasks], so they never have
/// conflict markers. The result is one commit after the received ones, and the
/// history is linear. It is sent before local files are changed, so nothing is
/// lost if the application is killed at any moment.
///
/// Only the given files are committed. If others prevent synchronization, it
/// fails and nothing is changed.
class GitSyncProvider implements SyncProvider {
  static const int _maxAttempts = 5;

  /// Paths to files with tasks, usually TODO.txt and DONE.txt. The first one
  /// selects the repository. Missing files are created if they are received.
  final List<String> paths;

  /// The message of new commits.
  final String message;

  /// How long one `git` command can work, because changes of tasks wait.
  final Duration timeout;

  GitSyncProvider(
    this.paths, {
    this.message = 'chore: Update tasks',
    this.timeout = const Duration(minutes: 1),
  }) : assert(paths.isNotEmpty);

  @override
  String get id => 'git';

  @override
  Future<SyncStatus> status() async {
    final (root, files) = await _open();
    if (await _conflict(root) case final conflict?) return conflict;
    final changes = await _git(root, [
      'status',
      '--porcelain',
      '--',
      ...files.keys,
    ]);
    final (ahead, behind) = await _compare(root, await _upstreamOf(root));
    return changes.isEmpty && ahead + behind == 0
        ? const SyncStatus.synced()
        : const SyncStatus.pending();
  }

  @override
  Future<SyncStatus> sync() async {
    final (root, files) = await _open();
    if (await _conflict(root) case final conflict?) return conflict;

    await _upstreamOf(root); // Fails without the network if there is none.
    await _git(root, ['fetch', '--quiet']);
    for (var attempt = 1; attempt <= _maxAttempts; attempt++) {
      final head = (await _git(root, ['rev-parse', 'HEAD'])).trim();
      final upstream = await _upstreamOf(root);
      final plan = await _merge(root, files, head: head, upstream: upstream);

      if (plan.commit != upstream) {
        try {
          await _push(root, plan.commit);
        } on SyncException {
          // Another device could push at the same time.
          await _git(root, ['fetch', '--quiet']);
          if (await _upstreamOf(root) == upstream) rethrow;
          continue;
        }
      }
      if (await _apply(root, plan, head: head)) {
        return const SyncStatus.synced();
      }
    }
    throw const SyncException('Tasks are being changed by another program');
  }

  /// Returns the root of the repository and stores of files by their paths
  /// relative to it.
  Future<(String, Map<String, FileTaskStore>)> _open() async {
    // A file can be a link to a repository.
    Future<String?> resolve(String path) async {
      if (await File(path).exists()) return File(path).resolveSymbolicLinks();
      final parent = Directory(p.dirname(p.absolute(path)));
      if (!await parent.exists()) return null;
      return p.join(await parent.resolveSymbolicLinks(), p.basename(path));
    }

    final first = await resolve(paths.first);
    if (first == null) {
      throw SyncException('There is no directory ${p.dirname(paths.first)}');
    }
    final directory = p.dirname(first);
    final result = await _run(directory, ['rev-parse', '--show-toplevel']);
    if (result.exitCode != 0) {
      throw SyncException(
        '$directory is not in a Git repository',
        cause: result.error.trim(),
      );
    }
    final root = await Directory(result.output.trim()).resolveSymbolicLinks();

    final files = <String, FileTaskStore>{};
    for (final path in paths) {
      final file = await resolve(path);
      if (file == null || !p.isWithin(root, file)) {
        throw SyncException('$path is not in the repository $root');
      }
      final name = p.split(p.relative(file, from: root)).join('/');
      files[name] = FileTaskStore.fromPath(file);
    }
    return (root, files);
  }

  /// Returns a conflict if the user has not finished a merge or a rebase.
  Future<SyncStatus?> _conflict(String root) async {
    final unmerged = _names(
      await _git(root, ['diff', '--name-only', '--diff-filter=U', '-z']),
    );
    if (unmerged.isNotEmpty) return SyncStatus.conflict(unmerged);
    for (final name in ['MERGE_HEAD', 'rebase-merge', 'rebase-apply']) {
      final path = (await _git(root, ['rev-parse', '--git-path', name])).trim();
      if (await FileSystemEntity.type(p.join(root, path)) !=
          FileSystemEntityType.notFound) {
        throw SyncException('Finish the merge or the rebase in $root first');
      }
    }
    return null;
  }

  static List<String> _names(String output) => [
    for (final name in output.split('\x00'))
      if (name.isNotEmpty) name,
  ];

  Future<String> _upstreamOf(String root) async {
    final result = await _run(root, [
      'rev-parse',
      '--verify',
      '--quiet',
      '@{upstream}^{commit}',
    ]);
    if (result.exitCode != 0) {
      throw SyncException(
        'The current branch of $root has no upstream. '
        'Run "git push --set-upstream origin HEAD" there',
      );
    }
    return result.output.trim();
  }

  /// Returns numbers of commits that are not sent and not received.
  Future<(int, int)> _compare(String root, String upstream) async {
    final output = await _git(root, [
      'rev-list',
      '--left-right',
      '--count',
      'HEAD...$upstream',
    ]);
    final counts = output.trim().split(RegExp(r'\s+'));
    return (int.parse(counts[0]), int.parse(counts[1]));
  }

  /// Merges tasks in memory and creates a commit. Local files, the index and
  /// the branch stay the same.
  Future<_Plan> _merge(
    String root,
    Map<String, FileTaskStore> files, {
    required String head,
    required String upstream,
  }) async {
    final (ahead, behind) = await _compare(root, upstream);
    // Local commits are kept, unless there are received ones.
    final parent = behind == 0 ? head : upstream;
    var base = head;
    if (ahead > 0 && behind > 0) {
      final result = await _run(root, ['merge-base', head, upstream]);
      if (result.exitCode != 0) {
        throw SyncException('Branches in $root have no common commits');
      }
      base = result.output.trim();
      await _checkLocalCommits(root, files, base: base, head: head);
    }

    final changes = <_Change>[];
    for (final MapEntry(key: name, value: store) in files.entries) {
      final before = await _show(root, base, name);
      final received = await _show(root, parent, name);
      final current = await store.read();
      if (current == null && received == null) continue;
      // A missing file is not a request to remove all tasks from others.
      final merged = mergeTasks(
        base: before ?? '',
        ours: current ?? before ?? '',
        theirs: received ?? before ?? '',
      );
      final hash = await _run(root, [
        'hash-object',
        '-w',
        '--stdin',
        '--path=$name',
      ], input: merged);
      if (hash.exitCode != 0) throw _failure('hash-object', hash);
      changes.add((
        name: name,
        store: store,
        previous: current,
        next: merged,
        hash: hash.output.trim(),
      ));
    }

    final commit = await _withIndex((index) async {
      await _git(root, ['read-tree', parent], index: index);
      await _stage(root, changes, index: index);
      final tree = (await _git(root, ['write-tree'], index: index)).trim();
      final parentTree = await _git(root, ['rev-parse', '$parent^{tree}']);
      if (tree == parentTree.trim()) return parent;
      final arguments = ['commit-tree', tree, '-p', parent, '-m', message];
      return (await _git(root, arguments)).trim();
    });

    // Other files must be ready for this commit before it is sent.
    if (commit != head) {
      final indexPath = await _git(root, ['rev-parse', '--git-path', 'index']);
      await _withIndex((index) async {
        final current = File(p.join(root, indexPath.trim()));
        if (await current.exists()) await current.copy(index);
        await _run(root, ['update-index', '-q', '--refresh'], index: index);
        await _stage(root, changes, index: index);
        final arguments = ['read-tree', '-n', '-m', '-u', head, commit];
        final result = await _run(root, arguments, index: index);
        if (result.exitCode != 0) {
          throw SyncException(
            'Commit or remove changes of other files in $root first',
            cause: result.error.trim(),
          );
        }
      });
    }
    return (commit: commit, changes: changes);
  }

  /// Local commits are replaced with one, so they must not have other files.
  Future<void> _checkLocalCommits(
    String root,
    Map<String, FileTaskStore> files, {
    required String base,
    required String head,
  }) async {
    final output = await _git(root, [
      'log',
      '--format=',
      '--name-only',
      '-m',
      '-z',
      '$base..$head',
    ]);
    final others = _names(output).toSet()..removeAll(files.keys);
    if (others.isNotEmpty) {
      throw SyncException(
        'Local commits in $root change other files (${others.join(', ')}). '
        'Run "git pull --rebase" and "git push" there',
      );
    }
  }

  /// Changes local files after the commit is sent.
  ///
  /// Returns `false` if tasks have just been changed by another program. Then
  /// they must be merged again.
  Future<bool> _apply(String root, _Plan plan, {required String head}) async {
    for (final change in plan.changes) {
      if (change.previous == change.next) continue;
      if (!await change.store.replace(change.previous, change.next)) {
        return false;
      }
    }
    if (plan.commit == head) return true;
    await _run(root, ['update-index', '-q', '--refresh']);
    await _stage(root, plan.changes);
    await _git(root, ['read-tree', '-m', '-u', head, plan.commit]);
    await _git(root, [
      'update-ref',
      '-m',
      'tasukami: synchronize',
      'HEAD',
      plan.commit,
      head,
    ]);
    await _run(root, ['update-index', '-q', '--refresh']);
    return true;
  }

  Future<void> _stage(
    String root,
    List<_Change> changes, {
    String? index,
  }) async {
    for (final change in changes) {
      await _git(root, [
        'update-index',
        '--add',
        '--cacheinfo',
        '100644,${change.hash},${change.name}',
      ], index: index);
    }
  }

  // Does not depend on "push.default", because the names can be different.
  Future<void> _push(String root, String commit) async {
    final branch = (await _git(root, ['symbolic-ref', 'HEAD'])).trim();
    final upstream = (await _git(root, [
      'for-each-ref',
      '--format=%(upstream:remotename) %(upstream:remoteref)',
      branch,
    ])).trim().split(' ');
    await _git(root, [
      'push',
      '--quiet',
      upstream[0],
      '$commit:${upstream[1]}',
    ]);
  }

  /// Returns the text of a file in [commit], or `null` if there is no file.
  Future<String?> _show(String root, String commit, String name) async {
    final names = await _git(root, [
      'ls-tree',
      '--name-only',
      '--full-tree',
      '-z',
      commit,
      '--',
      name,
    ]);
    return names.isEmpty ? null : _git(root, ['show', '$commit:$name']);
  }

  /// Calls [action] with a path to a temporary index.
  static Future<T> _withIndex<T>(Future<T> Function(String path) action) async {
    final directory = await Directory.systemTemp.createTemp('tasukami_git_');
    try {
      return await action(p.join(directory.path, 'index'));
    } finally {
      await directory.delete(recursive: true);
    }
  }

  Future<String> _git(
    String directory,
    List<String> arguments, {
    String? index,
  }) async {
    final result = await _run(directory, arguments, index: index);
    if (result.exitCode != 0) throw _failure(arguments.first, result);
    return result.output;
  }

  static SyncException _failure(String command, _Result result) {
    final error = result.error.trim();
    return SyncException(
      'git $command failed: '
      '${error.isEmpty ? result.output.trim() : error}',
    );
  }

  Future<_Result> _run(
    String directory,
    List<String> arguments, {
    String? index,
    String input = '',
  }) async {
    final Process process;
    try {
      process = await Process.start(
        'git',
        ['-c', 'core.quotePath=false', ...arguments],
        workingDirectory: directory,
        // Do not wait for a password that can not be typed.
        environment: {
          'GIT_TERMINAL_PROMPT': '0',
          'LC_ALL': 'C',
          'GIT_INDEX_FILE': ?index,
        },
      );
    } on ProcessException catch (error) {
      throw SyncException('Can not run git', cause: error);
    }
    const decoder = Utf8Decoder(allowMalformed: true);
    final output = process.stdout.transform(decoder).join();
    final error = process.stderr.transform(decoder).join();
    try {
      process.stdin.add(utf8.encode(input));
      await process.stdin.close();
    } on IOException {
      // The program ended without reading, see its exit code.
    }
    var isTimeout = false;
    final exitCode = await process.exitCode.timeout(
      timeout,
      onTimeout: () {
        isTimeout = true;
        process.kill();
        return -1;
      },
    );
    if (isTimeout) {
      throw SyncException(
        'git ${arguments.first} did not finish in ${timeout.inSeconds} s',
      );
    }
    return (exitCode: exitCode, output: await output, error: await error);
  }
}

typedef _Result = ({int exitCode, String output, String error});

/// A file to write: the text that was read, the merged one and its hash in Git.
typedef _Change = ({
  String name,
  FileTaskStore store,
  String? previous,
  String next,
  String hash,
});

typedef _Plan = ({String commit, List<_Change> changes});
