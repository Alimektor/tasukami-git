import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:tasukami_core/tasukami_core_io.dart';
import 'package:tasukami_git/src/git.dart';
import 'package:tasukami_git/src/git_backend.dart';
import 'package:tasukami_git/src/merge_tasks.dart';
import 'package:tasukami_git/src/program_backend.dart';

/// Which tasks to use if they are both in local files and in the repository.
enum TaskSource {
  /// From the repository. Local files are backed up.
  remote,

  /// All tasks from both. Tasks removed from one of them long ago return,
  /// because there is no common version to compare with.
  merged,
}

/// Numbers of tasks in one file.
///
/// [isDifferent] is `true` if there are tasks on both sides and they are not
/// the same, so [TaskSource] matters.
typedef GitSetupFile = ({
  String name,
  int localTasks,
  int remoteTasks,
  bool isDifferent,
});

/// What [GitSetup.inspect] has found.
class GitSetupState {
  /// The directory of the first file, which is the root of the repository.
  final String directory;
  final String address;
  final String branch;

  /// `false` if there is no local repository yet.
  final bool hasRepository;

  /// Whether the local repository already has commits.
  final bool hasCommits;

  /// Whether Git does not know the author of commits, so [GitSetup.connect]
  /// needs it.
  final bool needsAuthor;

  /// Files with tasks.
  final List<GitSetupFile> files;

  /// Whether there are shared settings here, in the repository, or in both.
  /// They are merged without a question. The repository is more important.
  final bool hasSettings;

  /// The last commit of the remote repository, or `null` if it is empty.
  final String? _remoteCommit;

  const GitSetupState._({
    required this.directory,
    required this.address,
    required this.branch,
    required this.hasRepository,
    required this.hasCommits,
    required this.needsAuthor,
    required this.files,
    required this.hasSettings,
    required this._remoteCommit,
  });

  bool get isRemoteEmpty => _remoteCommit == null;

  /// Whether the user must choose a [TaskSource].
  bool get needsChoice => files.any((file) => file.isDifferent);
}

/// Creates a repository for files with tasks and connects it to a remote one,
/// so that `GitSyncProvider` can be used.
///
/// It asks nothing: an application shows [GitSetupState] to the user first.
class GitSetup {
  /// The same paths as in `GitSyncProvider`.
  final List<String> paths;

  /// The same path as in `GitSyncProvider`.
  final String? settings;

  /// Files near tasks that must never be committed, for example settings.
  /// Others in the directory are not committed too, but other programs can do
  /// it.
  final List<String> ignored;

  /// The message of the first commit.
  final String message;

  final GitBackend _git;

  /// [timeout] and [environment] are for the `git` program. They are not used
  /// with another [backend].
  GitSetup(
    this.paths, {
    this.settings,
    this.ignored = const [],
    this.message = 'chore: Add tasks',
    Duration timeout = const Duration(minutes: 5),
    Map<String, String> environment = const {},
    GitBackend? backend,
  }) : assert(paths.isNotEmpty),
       _git =
           backend ??
           ProgramBackend(timeout: timeout, environment: environment);

  /// Whether files are in a repository with an upstream branch.
  Future<bool> isConfigured() async {
    final file = await resolveFile(paths.first);
    if (file == null) return false;
    final root = await _git.rootOf(p.dirname(file));
    return root != null && await _git.upstreamOf(root) != null;
  }

  /// Returns the address of the remote repository if it is already set.
  ///
  /// Throws a [SyncException] if files can not be in their own repository.
  Future<String?> address() async => (await _open()).address;

  /// Checks access to the repository with this [address] and compares tasks.
  /// Nothing is changed.
  ///
  /// Throws a [SyncException] if these files can not be connected to it.
  Future<GitSetupState> inspect(String address) async {
    final local = await _open();
    var url = address.trim();
    if (url.isEmpty || url.startsWith('-') || url.contains(RegExp(r'\s'))) {
      throw SyncException('Invalid address of a repository: "$address"');
    }
    if (await Directory(url).exists()) url = p.absolute(url);
    if (local.address != null && local.address != url) {
      throw SyncException(
        '${local.directory} is already connected to ${local.address}',
      );
    }

    final (branch, commit) = await _findBranch(local.directory, url);
    if (commit != null && local.hasCommits) {
      throw SyncException(
        'Both ${local.directory} and $url have commits. Connect them with '
        '"git branch --set-upstream-to" there',
      );
    }
    var received = const <String, String>{};
    if (commit != null) {
      received = await _git.withRemote(url, branch, (root, commit) async {
        await _checkOtherFiles(root, commit, local);
        return {
          for (final name in local.files.keys)
            name: ?await _git.read(root, commit, name),
        };
      });
    }

    final files = <GitSetupFile>[];
    var hasSettings = false;
    for (final MapEntry(key: name, value: store) in local.files.entries) {
      final current = await store.read() ?? '';
      final remote = received[name] ?? '';
      if (name == local.settings) {
        hasSettings = _count(current) > 0 || _count(remote) > 0;
        continue;
      }
      files.add((
        name: name,
        localTasks: _count(current),
        remoteTasks: _count(remote),
        isDifferent:
            _count(current) > 0 && _count(remote) > 0 && current != remote,
      ));
    }
    return GitSetupState._(
      directory: local.directory,
      address: url,
      branch: local.hasCommits ? local.branch : branch,
      hasRepository: local.hasRepository,
      hasCommits: local.hasCommits,
      needsAuthor: !await _git.hasAuthor(local.directory),
      files: List.unmodifiable(files),
      hasSettings: hasSettings,
      remoteCommit: commit,
    );
  }

  /// Creates and connects the repository after [inspect].
  ///
  /// Tasks are sent before local files are changed. Files with different tasks
  /// are backed up, and names of the copies are returned. If it fails, a new
  /// local repository is removed.
  ///
  /// [author] is saved only in this repository.
  Future<List<String>> connect(
    GitSetupState state, {
    TaskSource source = TaskSource.remote,
    GitAuthor? author,
  }) async {
    final local = await _open();
    final directory = state.directory;
    if (local.directory != directory ||
        local.hasRepository != state.hasRepository ||
        local.hasCommits != state.hasCommits) {
      throw SyncException('$directory has been changed. Try again');
    }
    if (state.needsAuthor && author == null) {
      throw const SyncException('Git needs a name and an email for commits');
    }

    var isConnected = false;
    try {
      if (!local.hasRepository) await _git.create(directory, state.branch);
      if (author != null) await _git.setAuthor(directory, author);
      if (local.address == null) await _git.addRemote(directory, state.address);
      await _ignore(directory);
      if (local.hasCommits) {
        final head = await _git.headOf(directory);
        await _git.push(directory, head!, branch: state.branch);
        await _git.setUpstream(directory, state.branch);
        isConnected = true;
        return const [];
      }

      await _git.fetch(directory);
      final received = await _git.receivedCommit(directory, state.branch);
      if (received != state._remoteCommit) {
        throw SyncException('${state.address} has been changed. Try again');
      }
      if (received != null) await _checkOtherFiles(directory, received, local);
      final (commit, changes) = await _commit(local, state, source);
      if (commit != received) {
        await _git.push(directory, commit, branch: state.branch);
      }

      final backups = await _write(directory, changes);
      await _git.start(directory, state.branch, commit);
      await _git.setUpstream(directory, state.branch);
      isConnected = true;
      return backups;
    } finally {
      if (!isConnected) await _undo(local);
    }
  }

  /// Removes only what [connect] has created.
  Future<void> _undo(_Local local) async {
    if (!local.hasRepository) {
      final git = Directory(p.join(local.directory, '.git'));
      if (await git.exists()) await git.delete(recursive: true);
    } else if (local.address == null) {
      await _git.removeRemote(local.directory);
    }
  }

  Future<_Local> _open() async {
    final first = await resolveFile(paths.first);
    if (first == null) {
      throw SyncException('There is no directory ${p.dirname(paths.first)}');
    }
    final directory = p.dirname(first);
    final files = <String, FileTaskStore>{};
    String? settingsName;
    for (final path in [...paths, ?settings]) {
      final file = await resolveFile(path);
      if (file == null || !p.isWithin(directory, file)) {
        throw SyncException('$path must be in $directory to synchronize it');
      }
      final name = p.split(p.relative(file, from: directory)).join('/');
      files[name] = FileTaskStore.fromPath(file);
      if (path == settings) settingsName = name;
    }

    final root = await _git.rootOf(directory);
    if (root == null) {
      // A damaged repository. [_undo] would remove it with its commits.
      final path = p.join(directory, '.git');
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        throw SyncException(
          'Git can not read $path. Repair it, or move it to another place',
        );
      }
      return (
        directory: directory,
        files: files,
        settings: settingsName,
        hasRepository: false,
        hasCommits: false,
        branch: '',
        address: null,
      );
    }
    if (!p.equals(root, directory)) {
      throw SyncException(
        '$directory is inside another repository, $root. '
        'Move tasks to a separate directory',
      );
    }
    final hasCommits = await _git.headOf(directory) != null;
    final branch = await _git.branchOf(directory);
    if (branch == null) {
      throw SyncException('There is no current branch in $directory');
    }
    if (!hasCommits && !await _git.isIndexEmpty(directory)) {
      throw SyncException('Commit or unstage files in $directory first');
    }
    return (
      directory: directory,
      files: files,
      settings: settingsName,
      hasRepository: true,
      hasCommits: hasCommits,
      branch: branch,
      address: await _git.addressOf(directory),
    );
  }

  /// Returns the main branch of the remote repository and its last commit.
  Future<(String, String?)> _findBranch(String directory, String url) async {
    final (:main, commits: branches) = await _git.branchesOf(directory, url);
    if (branches.isEmpty) return (main ?? 'main', null);
    for (final name in [?main, 'main', 'master']) {
      if (branches[name] case final commit?) return (name, commit);
    }
    if (branches.length == 1) {
      return (branches.keys.single, branches.values.single);
    }
    throw SyncException(
      'Choose the default branch of $url: ${branches.keys.join(', ')}',
    );
  }

  /// Other files of the repository must not replace local ones.
  Future<void> _checkOtherFiles(
    String repository,
    String commit,
    _Local local,
  ) async {
    final names = await _git.filesOf(repository, commit);
    final own = {for (final name in local.files.keys) name.toLowerCase(): name};
    final existing = <String>[];
    for (final name in names) {
      if (local.files.containsKey(name)) continue;
      if (own[name.toLowerCase()] case final expected?) {
        throw SyncException(
          'The repository has $name instead of $expected. Rename one of them',
        );
      }
      final path = p.joinAll([local.directory, ...name.split('/')]);
      if (await FileSystemEntity.type(path, followLinks: false) !=
          FileSystemEntityType.notFound) {
        existing.add(name);
      }
    }
    if (existing.isNotEmpty) {
      throw SyncException(
        'These files are both in the repository and in ${local.directory}: '
        '${existing.join(', ')}. Move or remove local ones',
      );
    }
  }

  /// Creates a commit with tasks after the remote one. Files are not changed.
  Future<(String, List<_Change>)> _commit(
    _Local local,
    GitSetupState state,
    TaskSource source,
  ) async {
    final directory = local.directory;
    final parent = state._remoteCommit;
    final changes = <_Change>[];
    for (final (index, MapEntry(key: name, value: store))
        in local.files.entries.indexed) {
      final current = await store.read();
      final received = parent == null
          ? null
          : await _git.read(directory, parent, name);
      final String next;
      if (name == local.settings) {
        if (current == null && received == null) continue;
        final result = mergeSettings(
          base: '',
          ours: received ?? '',
          theirs: current ?? '',
        );
        // A mistake is not sent. The first synchronization works with it.
        if (received == null && !result.isValid) continue;
        next = result.isValid ? result.text : received!;
      } else if (received == null) {
        // A new list can be empty, but the repository must have a commit.
        if (current == null && index > 0) continue;
        next = current ?? '';
      } else if (current == null || _count(current) == 0) {
        next = received;
      } else {
        next = switch (source) {
          TaskSource.remote => received,
          TaskSource.merged => mergeTasks(
            base: '',
            ours: received,
            theirs: current,
          ),
        };
      }
      changes.add((name: name, store: store, previous: current, next: next));
    }

    final commit = await _git.createCommit(
      directory,
      parent: parent,
      files: {for (final change in changes) change.name: change.next},
      message: message,
    );
    return (commit, changes);
  }

  Future<List<String>> _write(String directory, List<_Change> changes) async {
    final backups = <String>[];
    for (final (:name, :store, :previous, :next) in changes) {
      if (previous == next) continue;
      if (previous != null && _count(previous) > 0) {
        backups.add(await _backUp(directory, name, previous));
      }
      if (!await store.replace(previous, next)) {
        throw const SyncException(
          'Tasks are being changed by another program. Try again',
        );
      }
    }
    return backups;
  }

  static Future<String> _backUp(
    String directory,
    String name,
    String text,
  ) async {
    for (var number = 0; ; number++) {
      final copy = number == 0 ? '$name.bak' : '$name.$number.bak';
      final file = File(p.joinAll([directory, ...copy.split('/')]));
      if (await file.exists()) continue;
      await file.create(exclusive: true);
      await file.writeAsString(text, flush: true);
      return copy;
    }
  }

  /// Uses a local list, so it is not sent to other devices.
  Future<void> _ignore(String directory) async {
    final file = File(await _git.excludePathOf(directory));
    await file.parent.create(recursive: true);
    final text = await file.exists() ? await file.readAsString() : '';
    final lines = text.split('\n').map((line) => line.trim()).toSet();
    final added = [
      '*.bak',
      for (final path in ignored)
        if (await resolveFile(path) case final file?
            when p.isWithin(directory, file))
          '/${p.split(p.relative(file, from: directory)).join('/')}',
    ].where((line) => !lines.contains(line));
    if (added.isEmpty) return;
    final separator = text.isEmpty || text.endsWith('\n') ? '' : '\n';
    await file.writeAsString('$text$separator${added.join('\n')}\n');
  }

  static int _count(String text) =>
      text.split('\n').where((line) => line.trim().isNotEmpty).length;
}

typedef _Local = ({
  String directory,
  Map<String, FileTaskStore> files,

  /// The name of one of [files], or `null`.
  String? settings,
  bool hasRepository,
  bool hasCommits,
  String branch,
  String? address,
});

typedef _Change = ({
  String name,
  FileTaskStore store,
  String? previous,
  String next,
});
