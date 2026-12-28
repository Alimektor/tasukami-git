# Tasukami Git / タスク神 Git #

> Synchronization of `TODO.txt` using Git for [tasukami_core](https://pub.dev/packages/tasukami_core).

- Tasks are merged one by one, so there are no conflict markers in `TODO.txt`, even if tasks were added on several devices.
- The history is linear: local changes are one commit after the received ones.
- The commit is sent before local files are changed, so nothing is lost if the application is killed.
- The `git` program is used with your settings and SSH keys.

## Usage ##

Create a separate repository for tasks. Its branch must have an upstream:

```bash
git push --set-upstream origin HEAD
```

```dart
import 'package:tasukami_core/tasukami_core_io.dart';
import 'package:tasukami_git/tasukami_git.dart';

Future<void> main() async {
  final service = await TaskService.open(FileTaskStore.fromPath('TODO.txt'));
  final status = await service.sync(GitSyncProvider(['TODO.txt', 'DONE.txt']));
  print(status);
}
```

If synchronization is impossible, a `SyncException` is thrown. Changes of tasks stay in the files and are sent next time.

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

[GPL-3.0-or-later](LICENSE)
