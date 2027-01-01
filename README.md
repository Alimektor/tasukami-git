# Tasukami Git / タスク神 Git #

> Synchronization of `TODO.txt` using Git for [tasukami_core](https://pub.dev/packages/tasukami_core).

- Tasks are merged one by one, so there are no conflict markers in `TODO.txt`, even if tasks were added on several devices.
- The history is linear: local changes are one commit after the received ones.
- The commit is sent before local files are changed, so nothing is lost if the application is killed.
- The `git` program is used with your settings and SSH keys, or [another implementation](#without-the-git-program).

## Usage ##

Tasks need a separate repository, and its branch must have an upstream. `GitSetup` creates it in the directory with tasks. Create an empty private repository on a server first:

```dart
final setup = GitSetup(['TODO.txt', 'DONE.txt']);
if (!await setup.isConfigured()) {
  // Changes nothing. Show the result to the user.
  final state = await setup.inspect('git@github.com:<user>/todo.git');
  // If state.needsChoice, tasks are different here and there.
  // If state.needsAuthor, Git needs a name and an email.
  await setup.connect(
    state,
    source: TaskSource.remote,
    author: (name: 'Me', email: 'me@example.com'),
  );
}
```

Replaced files are kept as `TODO.txt.bak`. Then synchronize:

```dart
import 'package:tasukami_core/tasukami_core_io.dart';
import 'package:tasukami_git/tasukami_git.dart';

Future<void> main() async {
  final service = await TaskService.open(FileTaskStore.fromPath('TODO.txt'));
  final status = await service.sync(GitSyncProvider(['TODO.txt', 'DONE.txt']));
  print(status);
}
```

To synchronize [settings for all devices](https://pub.dev/packages/tasukami_core), pass the path to them to both classes: `settings: config.sharedFileFor('TODO.txt')`. They are merged by keys. With a mistake, they are not sent, but tasks are.

If synchronization is impossible, a `SyncException` is thrown. Changes of tasks stay in the files and are sent next time.

## Without the git program ##

There is no `git` program on Android and iOS. Implement `GitBackend` with a library, such as `git2dart`, and pass it to both classes. Merging and the order of operations stay the same:

```dart
GitSyncProvider(paths, backend: MyBackend());
GitSetup(paths, backend: MyBackend());
```

`package:tasukami_git/backend_checks.dart` has checks for tests of an implementation, mostly for errors: a wrong answer instead of an error damages files. The `git` program is necessary for them:

```dart
gitBackendChecks.forEach(
  (name, check) => test(name, () => check(MyBackend())),
);
```

## Merging ##

| Changes on two devices | Result |
| --- | --- |
| Different tasks are added, changed or removed | All changes |
| The same change | It is made once |
| A task is changed differently | Both versions are kept |
| A task is changed and removed | The changed one is kept |

`mergeTasks` does not need the `git` program or `dart:io`: import `package:tasukami_git/merge.dart`.

## Limitations ##

- Only the given files are committed. If local changes or commits of other files prevent synchronization, it fails and changes nothing.
- Commits that were not sent are replaced with one if there are received commits.
- `pre-commit` and `commit-msg` hooks are not run, and commits are not signed.

## License ##

Copyright (C) 2025-2026 Alimektor

[AGPL-3.0-or-later](LICENSE)
