import 'package:tasukami_core/tasukami_core.dart';

/// The author of commits.
typedef GitAuthor = ({String name, String email});

/// Branches of a remote repository with their last commits. [main] is the
/// default one, if it is known.
typedef GitBranches = ({String? main, Map<String, String> commits});

/// What `GitSyncProvider` and `GitSetup` need from Git.
///
/// By default the `git` program is used. Where there is no such program, for
/// example on Android, an application can implement this with a library.
///
/// Merging of tasks and the order of operations are not a part of it, so they
/// are the same everywhere.
///
/// `root` is the directory of a repository, names of files are relative to it
/// and always have "/". The only remote for new repositories is "origin".
/// Methods throw a [SyncException] if they fail. Those that use the network
/// must end in a reasonable time.
abstract interface class GitBackend {
  /// Returns the root of the repository with [directory], or `null` if there is
  /// none. Throws a [SyncException] if there is one, but it can not be used.
  Future<String?> rootOf(String directory);

  /// Returns the last commit, or `null` if there are no commits yet.
  Future<String?> headOf(String root);

  /// Returns the name of the current branch, or `null` if there is none. The
  /// branch can have no commits yet.
  Future<String?> branchOf(String root);

  /// Returns the last received commit of the upstream branch, or `null` if the
  /// current branch has no upstream.
  Future<String?> upstreamOf(String root);

  /// Returns files with conflicts.
  ///
  /// Throws a [SyncException] if there are none of them, but the user has not
  /// finished a merge or a rebase.
  Future<List<String>> conflictsOf(String root);

  /// Whether any of these files is not the same as in the last commit.
  Future<bool> hasChanges(String root, Iterable<String> names);

  /// Returns how many commits only [first] and only [second] have.
  Future<(int, int)> compare(String root, String first, String second);

  /// Returns the last common commit, or `null`.
  Future<String?> mergeBaseOf(String root, String first, String second);

  /// Returns files changed by every commit after [base] up to [head].
  Future<Set<String>> changedFiles(String root, String base, String head);

  /// Returns all files of [commit].
  Future<List<String>> filesOf(String root, String commit);

  /// Returns the text of a file in [commit], or `null` if there is no file.
  /// Throws a [SyncException] if it is not in UTF-8, because it would be damaged.
  Future<String?> read(String root, String commit, String name);

  /// Creates a commit with [files] after [parent] and returns it. Other files
  /// stay as in [parent]. Returns [parent] if nothing changes.
  ///
  /// The working directory, the index and branches must stay the same.
  Future<String> createCommit(
    String root, {
    required String? parent,
    required Map<String, String> files,
    required String message,
  });

  /// Throws a [SyncException] if [update] with the same arguments is
  /// impossible because of changes of other files. Changes nothing.
  Future<void> checkUpdate(
    String root, {
    required String from,
    required String to,
    required Set<String> names,
  });

  /// Moves the current branch and the index from one commit to another.
  ///
  /// Files with these [names] are already written and must not be touched.
  /// Others are updated, but their changes that are not committed are kept.
  Future<void> update(
    String root, {
    required String from,
    required String to,
    required Set<String> names,
  });

  /// Receives commits from the upstream of the current branch, or from
  /// "origin" if there is no upstream.
  Future<void> fetch(String root);

  /// Sends [commit] to the upstream of the current branch, or to [branch] of
  /// "origin". Must fail if the server has other commits.
  Future<void> push(String root, String commit, {String? branch});

  /// Whether Git knows the author of commits made in [directory], which can be
  /// not in a repository yet.
  Future<bool> hasAuthor(String directory);

  /// Saves the author only for this repository.
  Future<void> setAuthor(String root, GitAuthor author);

  /// Returns the address of "origin", or `null`.
  Future<String?> addressOf(String root);

  Future<void> addRemote(String root, String address);

  Future<void> removeRemote(String root);

  /// Returns branches of the repository with this [address]. [directory] is
  /// used only for settings.
  Future<GitBranches> branchesOf(String directory, String address);

  /// Receives the last commit of [branch] to a temporary repository and calls
  /// [action] with its root and this commit.
  Future<T> withRemote<T>(
    String address,
    String branch,
    Future<T> Function(String root, String commit) action,
  );

  /// Creates an empty repository with this current branch.
  Future<void> create(String directory, String branch);

  /// Whether the index has no files.
  Future<bool> isIndexEmpty(String root);

  /// Returns the last received commit of [branch] of "origin", or `null`.
  Future<String?> receivedCommit(String root, String branch);

  /// Makes [branch] with this [commit] the current one in a repository without
  /// commits. Creates missing files and does not replace existing ones.
  Future<void> start(String root, String branch, String commit);

  /// Makes [branch] of "origin" the upstream of the current one.
  Future<void> setUpstream(String root, String branch);

  /// Returns the path to the local list of ignored files.
  Future<String> excludePathOf(String root);
}
