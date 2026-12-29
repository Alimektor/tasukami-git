# Changelog #

## 0.1.5 ##

- The license is AGPL-3.0-or-later. Previous versions stay under GPL-3.0-or-later.

## 0.1.4 ##

- `GitSyncProvider` and `GitSetup` have the `settings` parameter: a file with settings for all devices, which is merged by keys.

## 0.1.3 ##

- The default message of commits is `chore(tasukami): Sync update`.

## 0.1.2 ##

- Require Dart 3.14.
- Use Git without the `git` program, for example on Android: implement `GitBackend` with a library and pass it to `GitSyncProvider` and `GitSetup`.

## 0.1.1 ##

- Create a repository for tasks and connect it to a remote one with `GitSetup`.

## 0.1.0 ##

First public release.

- Synchronize `TODO.txt` and `DONE.txt` using the `git` program with `GitSyncProvider`.
- Merge tasks changed on several devices without conflicts with `mergeTasks`.
