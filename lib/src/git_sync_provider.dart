import 'package:path/path.dart' as p;
import 'package:tasukami_core/tasukami_core_io.dart';
import 'package:tasukami_git/src/git.dart';
import 'package:tasukami_git/src/git_backend.dart';
import 'package:tasukami_git/src/merge_tasks.dart';
import 'package:tasukami_git/src/program_backend.dart';

/// Synchronizes files with tasks using Git: the `git` program with its settings
/// or another [GitBackend].
///
/// The repository must already exist, and its current branch must have an
/// upstream. It is better to have a separate repository for tasks.
///
/// Files with tasks are merged in memory with [mergeTasks], so they never have
/// conflict markers. The result is one commit after the received ones, and the
/// history is linear. It is sent before local files are changed, so nothing is
/// lost if the application is killed at any moment.
///
/// Shared [settings] are merged by keys with [mergeSettings]. If they have a
/// mistake, they are not sent, but tasks are.
///
/// Only the given files are committed. If others prevent synchronization, it
/// fails and nothing is changed.
class GitSyncProvider implements SyncProvider {
  static const int _maxAttempts = 5;

  /// Paths to files with tasks, usually TODO.txt and DONE.txt. The first one
  /// selects the repository. Missing files are created if they are received.
  final List<String> paths;

  /// The path to a file with settings for all devices, see
  /// [TasukamiConfig.sharedFile]. It can be missing.
  final String? settings;

  /// The message of new commits.
  final String message;

  final GitBackend _git;

  /// [timeout] is for one `git` command, because changes of tasks wait. It is
  /// not used with another [backend].
  GitSyncProvider(
    this.paths, {
    this.settings,
    this.message = 'chore(tasukami): Sync update',
    Duration timeout = const Duration(minutes: 1),
    GitBackend? backend,
  }) : assert(paths.isNotEmpty),
       _git = backend ?? ProgramBackend(timeout: timeout);

  @override
  String get id => 'git';

  @override
  Future<SyncStatus> status() async {
    final (root, files) = await _open();
    final conflicts = await _git.conflictsOf(root);
    if (conflicts.isNotEmpty) return SyncStatus.conflict(conflicts);
    final hasChanges = await _git.hasChanges(root, files.keys);
    final (ahead, behind) = await _git.compare(
      root,
      await _headOf(root),
      await _upstreamOf(root),
    );
    return !hasChanges && ahead + behind == 0
        ? const SyncStatus.synced()
        : const SyncStatus.pending();
  }

  @override
  Future<SyncStatus> sync() async {
    final (root, files) = await _open();
    final conflicts = await _git.conflictsOf(root);
    if (conflicts.isNotEmpty) return SyncStatus.conflict(conflicts);

    await _upstreamOf(root); // Fails without the network if there is none.
    await _git.fetch(root);
    for (var attempt = 1; attempt <= _maxAttempts; attempt++) {
      final head = await _headOf(root);
      final upstream = await _upstreamOf(root);
      final plan = await _merge(root, files, head: head, upstream: upstream);

      if (plan.commit != upstream) {
        try {
          await _git.push(root, plan.commit);
        } on SyncException {
          // Another device could push at the same time.
          await _git.fetch(root);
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
    final first = await resolveFile(paths.first);
    if (first == null) {
      throw SyncException('There is no directory ${p.dirname(paths.first)}');
    }
    final directory = p.dirname(first);
    final root = await _git.rootOf(directory);
    if (root == null) {
      throw SyncException('$directory is not in a Git repository');
    }

    final files = <String, FileTaskStore>{};
    for (final path in [...paths, ?settings]) {
      final file = await resolveFile(path);
      if (file == null || !p.isWithin(root, file)) {
        throw SyncException('$path is not in the repository $root');
      }
      final name = p.split(p.relative(file, from: root)).join('/');
      files[name] = FileTaskStore.fromPath(file);
    }
    return (root, files);
  }

  Future<String> _headOf(String root) async =>
      await _git.headOf(root) ??
      (throw SyncException('There are no commits in $root'));

  Future<String> _upstreamOf(String root) async =>
      await _git.upstreamOf(root) ??
      (throw SyncException(
        'The current branch of $root has no upstream. '
        'Run "git push --set-upstream origin HEAD" there',
      ));

  Future<String?> _settingsName(String root) async {
    final path = settings;
    final file = path == null ? null : await resolveFile(path);
    return file == null
        ? null
        : p.split(p.relative(file, from: root)).join('/');
  }

  /// Merges tasks in memory and creates a commit. Local files, the index and
  /// the branch stay the same.
  Future<_Plan> _merge(
    String root,
    Map<String, FileTaskStore> files, {
    required String head,
    required String upstream,
  }) async {
    final (ahead, behind) = await _git.compare(root, head, upstream);
    // Local commits are kept, unless there are received ones.
    final parent = behind == 0 ? head : upstream;
    var base = head;
    if (ahead > 0 && behind > 0) {
      base =
          await _git.mergeBaseOf(root, head, upstream) ??
          (throw SyncException('Branches in $root have no common commits'));
      await _checkLocalCommits(root, files, base: base, head: head);
    }

    final settingsName = await _settingsName(root);
    final changes = <_Change>[];
    for (final MapEntry(key: name, value: store) in files.entries) {
      final before = await _git.read(root, base, name);
      final received = await _git.read(root, parent, name);
      final current = await store.read();
      if (current == null && received == null) continue;
      // A missing file is not a request to remove all tasks from others.
      final old = before ?? '';
      final ours = current ?? old;
      final theirs = received ?? old;
      final String merged;
      var isSent = true;
      if (name == settingsName) {
        final result = mergeSettings(base: old, ours: ours, theirs: theirs);
        merged = result.text;
        isSent = result.isValid;
      } else {
        merged = mergeTasks(base: old, ours: ours, theirs: theirs);
      }
      changes.add((
        name: name,
        store: store,
        previous: current,
        next: merged,
        isSent: isSent,
      ));
    }

    final commit = await _git.createCommit(
      root,
      parent: parent,
      files: {
        for (final change in changes)
          if (change.isSent) change.name: change.next,
      },
      message: message,
    );
    // Other files must be ready for this commit before it is sent.
    if (commit != head) {
      await _git.checkUpdate(
        root,
        from: head,
        to: commit,
        names: _namesOf(changes),
      );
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
    final others = (await _git.changedFiles(
      root,
      base,
      head,
    )).difference(files.keys.toSet());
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
    if (plan.commit != head) {
      await _git.update(
        root,
        from: head,
        to: plan.commit,
        names: _namesOf(plan.changes),
      );
    }
    return true;
  }

  static Set<String> _namesOf(List<_Change> changes) => {
    for (final change in changes) change.name,
  };
}

/// A file to write: the text that was read and the merged one, which is only
/// for this device if it is not [isSent].
typedef _Change = ({
  String name,
  FileTaskStore store,
  String? previous,
  String next,
  bool isSent,
});

typedef _Plan = ({String commit, List<_Change> changes});
