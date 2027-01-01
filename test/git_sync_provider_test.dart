@TestOn('vm')
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:tasukami_core/tasukami_core_io.dart';
import 'package:tasukami_git/tasukami_git.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;

  String git(String directory, List<String> arguments) {
    final result = Process.runSync(
      'git',
      arguments,
      workingDirectory: p.join(dir.path, directory),
    );
    if (result.exitCode != 0) fail('git $arguments: ${result.stderr}');
    return '${result.stdout}'.trim();
  }

  File file(String device, [String name = 'TODO.txt']) =>
      File(p.join(dir.path, device, name));

  GitSyncProvider provider(String device) =>
      GitSyncProvider([file(device).path, file(device, 'DONE.txt').path]);

  Future<SyncState> sync(String device) async =>
      (await provider(device).sync()).state;

  // Git for Windows sets "core.autocrlf" to true, other tests need one result.
  void clone(String device, {bool autocrlf = false}) {
    git('', [
      'clone',
      '--quiet',
      '-c',
      'core.autocrlf=$autocrlf',
      'remote.git',
      device,
    ]);
    git(device, ['config', 'user.name', device]);
    git(device, ['config', 'user.email', '$device@example.com']);
    git(device, ['config', 'commit.gpgSign', 'false']);
  }

  Matcher throwsSync(String text) => throwsA(
    isA<SyncException>().having((e) => e.message, 'message', contains(text)),
  );

  setUp(() {
    dir = Directory.systemTemp.createTempSync('tasukami_git_');
    git('', ['init', '--quiet', '--bare', '-b', 'main', 'remote.git']);
    clone('laptop');
    git('laptop', ['checkout', '--quiet', '-B', 'main']);
    file('laptop').writeAsStringSync('One\nTwo\n');
    git('laptop', ['add', '.']);
    git('laptop', ['commit', '--quiet', '-m', 'Start']);
    git('laptop', ['push', '--quiet', '-u', 'origin', 'main']);
    clone('phone');
  });
  tearDown(() => dir.deleteSync(recursive: true));

  test('sends and receives changes', () async {
    expect((await provider('laptop').status()).state, SyncState.synced);
    file('laptop').writeAsStringSync('One\nTwo\nThree\n');
    file('laptop', 'DONE.txt').writeAsStringSync('x Zero\n');
    expect((await provider('laptop').status()).state, SyncState.pending);

    expect(await sync('laptop'), SyncState.synced);
    expect((await provider('laptop').status()).state, SyncState.synced);
    expect(await sync('phone'), SyncState.synced);
    expect(file('phone').readAsStringSync(), 'One\nTwo\nThree\n');
    expect(file('phone', 'DONE.txt').readAsStringSync(), 'x Zero\n');

    // Nothing is committed without changes.
    final head = git('phone', ['rev-parse', 'HEAD']);
    expect(await sync('phone'), SyncState.synced);
    expect(git('phone', ['rev-parse', 'HEAD']), head);
  });

  test('works with "core.autocrlf", as in Git for Windows', () async {
    clone('windows', autocrlf: true);
    expect(file('windows').readAsStringSync(), 'One\r\nTwo\r\n');
    expect((await provider('windows').status()).state, SyncState.synced);

    file('windows').writeAsStringSync('One\r\nTwo\r\nWindows\r\n');
    file('phone').writeAsStringSync('x One\nTwo\n');
    expect(await sync('phone'), SyncState.synced);
    expect(await sync('windows'), SyncState.synced);
    expect(await sync('phone'), SyncState.synced);
    expect(file('phone').readAsStringSync(), 'x One\nTwo\nWindows\n');
    expect(file('windows').readAsLinesSync(), ['x One', 'Two', 'Windows']);
    expect(git('windows', ['status', '--porcelain']), isEmpty);

    // Ends of lines are not a change.
    final head = git('windows', ['rev-parse', 'HEAD']);
    expect(await sync('windows'), SyncState.synced);
    expect(git('windows', ['rev-parse', 'HEAD']), head);
  });

  test('merges tasks changed on both devices', () async {
    file('laptop').writeAsStringSync('One\nTwo\nLaptop\n');
    file('phone').writeAsStringSync('x One\nTwo\nТелефон\n');
    expect(await sync('laptop'), SyncState.synced);
    expect(await sync('phone'), SyncState.synced);
    expect(await sync('laptop'), SyncState.synced);

    final text = file('laptop').readAsStringSync();
    expect(text.trim().split('\n').toSet(), {
      'x One',
      'Two',
      'Laptop',
      'Телефон',
    });
    expect(file('phone').readAsStringSync(), text);
    expect(git('phone', ['status', '--porcelain']), isEmpty);
  });

  test('merges a file added on both devices', () async {
    file('laptop', 'DONE.txt').writeAsStringSync('x A\n');
    file('phone', 'DONE.txt').writeAsStringSync('x B\n');
    await sync('laptop');
    expect(await sync('phone'), SyncState.synced);
    expect(file('phone', 'DONE.txt').readAsLinesSync().toSet(), {'x A', 'x B'});
  });

  test('works with TaskService', () async {
    file('laptop').writeAsStringSync('One\nTwo\nLaptop\n');
    await sync('laptop');
    final service = await TaskService.open(FileTaskStore(file('phone')));
    await service.add(TaskItem.parse('Phone'));
    await service.sync(provider('phone'));
    expect([
      for (final entry in service.entries) entry.line,
    ], unorderedEquals(['One', 'Two', 'Laptop', 'Phone']));
  });

  test('does not touch other files', () async {
    file('laptop', 'staged').writeAsStringSync('1');
    git('laptop', ['add', 'staged']);
    file('laptop', 'new').writeAsStringSync('2');
    file('laptop').writeAsStringSync('One\n');
    expect(await sync('laptop'), SyncState.synced);
    expect(git('laptop', ['status', '--porcelain']).split('\n'), [
      'A  staged',
      '?? new',
    ]);
  });

  test('receives other files', () async {
    file('laptop', 'notes').writeAsStringSync('1');
    git('laptop', ['add', '.']);
    git('laptop', ['commit', '--quiet', '-m', 'Notes']);
    file('laptop').writeAsStringSync('One\nTwo\nLaptop\n');
    file('phone').writeAsStringSync('One\nTwo\nPhone\n');
    await sync('laptop');
    expect(await sync('phone'), SyncState.synced);
    expect(file('phone', 'notes').readAsStringSync(), '1');
    expect(git('phone', ['status', '--porcelain']), isEmpty);
  });

  test('changes nothing if other files prevent it', () async {
    file('laptop', 'notes').writeAsStringSync('laptop');
    git('laptop', ['add', '.']);
    git('laptop', ['commit', '--quiet', '-m', 'Notes']);
    await sync('laptop');
    final sent = git('laptop', ['rev-parse', 'HEAD']);

    const tasks = 'One\nTwo\nPhone\n';
    file('phone').writeAsStringSync(tasks);
    file('phone', 'notes').writeAsStringSync('phone');
    await expectLater(sync('phone'), throwsSync('changes of other files'));

    git('phone', ['add', 'notes']);
    git('phone', ['commit', '--quiet', '-m', 'Notes']);
    await expectLater(sync('phone'), throwsSync('(notes)'));

    expect(file('phone').readAsStringSync(), tasks);
    expect(file('phone', 'notes').readAsStringSync(), 'phone');
    expect(git('remote.git', ['rev-parse', 'main']), sent);
  });

  test('keeps the history linear', () async {
    for (var i = 0; i < 2; i++) {
      for (final device in ['laptop', 'phone']) {
        file(device).writeAsStringSync('$device $i\n', mode: FileMode.append);
        // Commits made without this package are sent too.
        git(device, ['commit', '--quiet', '-am', 'Manual']);
        file(device).writeAsStringSync('$device +$i\n', mode: FileMode.append);
        expect(await sync(device), SyncState.synced);
      }
    }
    await sync('laptop');
    expect(file('laptop').readAsLinesSync(), hasLength(10));
    expect(git('laptop', ['rev-list', '--merges', 'HEAD']), isEmpty);
    expect(
      git('laptop', ['log', '-1', '--format=%s']),
      'chore(tasukami): Sync update',
    );
  });

  test('merges again if another device pushes at the same time', () async {
    file('laptop').writeAsStringSync('One\nTwo\nLaptop\n');
    file('phone').writeAsStringSync('One\nTwo\nPhone\n');
    // Another device pushes after this one has received changes.
    final hook = File(p.join(dir.path, 'phone', '.git', 'hooks', 'pre-push'));
    hook
      ..createSync(recursive: true)
      ..writeAsStringSync(
        '#!/bin/sh\nrm "\$0"\nunset \$(git rev-parse --local-env-vars)\n'
        'cd ../laptop && git commit -qam Race && git push -q\n',
      );
    Process.runSync('chmod', ['+x', hook.path]);
    expect(await sync('phone'), SyncState.synced);
    expect(hook.existsSync(), isFalse);
    expect(file('phone').readAsLinesSync().toSet(), {
      'One',
      'Two',
      'Laptop',
      'Phone',
    });
    await sync('laptop');
    expect(file('laptop').readAsStringSync(), file('phone').readAsStringSync());
  }, testOn: '!windows');

  test('keeps a change made during synchronization', () async {
    file('laptop').writeAsStringSync('One\nTwo\nLaptop\n');
    await sync('laptop');
    file('phone').writeAsStringSync('One\nTwo\nPhone\n');
    final hook = File(p.join(dir.path, 'phone', '.git', 'hooks', 'pre-push'));
    hook
      ..createSync(recursive: true)
      ..writeAsStringSync('#!/bin/sh\nrm "\$0"\necho Editor >> TODO.txt\n');
    Process.runSync('chmod', ['+x', hook.path]);
    expect(await sync('phone'), SyncState.synced);
    expect(file('phone').readAsLinesSync().toSet(), {
      'One',
      'Two',
      'Laptop',
      'Phone',
      'Editor',
    });
    expect((await provider('phone').status()).state, SyncState.synced);
  }, testOn: '!windows');

  test('does not remove tasks if a file is missing', () async {
    file('phone').deleteSync();
    expect(await sync('phone'), SyncState.synced);
    expect(file('phone').readAsStringSync(), 'One\nTwo\n');

    git('laptop', ['rm', '--quiet', 'TODO.txt']);
    git('laptop', ['commit', '--quiet', '-m', 'Remove']);
    git('laptop', ['push', '--quiet']);
    expect(await sync('phone'), SyncState.synced);
    expect(file('phone').readAsStringSync(), 'One\nTwo\n');
  });

  test('does not change a file that is not in UTF-8', () async {
    // A word in windows-1251.
    const bytes = [0xC4, 0xEE, 0xEC, 0x0A];
    file('laptop').writeAsBytesSync(bytes);
    git('laptop', ['commit', '--quiet', '-am', 'Manual']);
    git('laptop', ['push', '--quiet']);
    final sent = git('remote.git', ['rev-parse', 'main']);

    file('phone').writeAsStringSync('One\nTwo\nPhone\n');
    await expectLater(sync('phone'), throwsSync('TODO.txt is not in UTF-8'));
    expect(git('remote.git', ['rev-parse', 'main']), sent);
    expect(file('phone').readAsStringSync(), 'One\nTwo\nPhone\n');
  });

  test('does not continue a merge of the user', () async {
    for (final device in ['laptop', 'phone']) {
      file(device).writeAsStringSync('One\nTwo\n$device\n');
      git(device, ['commit', '--quiet', '-am', device]);
    }
    git('laptop', ['push', '--quiet']);
    git('phone', ['fetch', '--quiet']);
    Process.runSync('git', [
      'merge',
      'origin/main',
    ], workingDirectory: p.join(dir.path, 'phone'));
    final head = git('phone', ['rev-parse', 'HEAD']);
    expect((await provider('phone').sync()).conflicts, ['TODO.txt']);

    git('phone', ['add', '.']);
    await expectLater(provider('phone').sync(), throwsSync('Finish the merge'));
    expect(git('phone', ['rev-parse', 'HEAD']), head);
  });

  test('uses the repository of a linked file', () async {
    Directory(p.join(dir.path, 'config')).createSync();
    final link = Link(p.join(dir.path, 'config', 'TODO.txt'))
      ..createSync(file('laptop').path);
    file('laptop').writeAsStringSync('Linked\n');
    await GitSyncProvider([link.path]).sync();
    await sync('phone');
    expect(file('phone').readAsStringSync(), 'Linked\n');
  }, testOn: '!windows');

  test('explains why synchronization is impossible', () async {
    Directory(p.join(dir.path, 'plain')).createSync();
    file('plain').writeAsStringSync('One\n');
    await expectLater(sync('plain'), throwsSync('is not in a Git repository'));
    await expectLater(sync('missing'), throwsSync('There is no directory'));
    await expectLater(
      GitSyncProvider([file('laptop').path, file('plain').path]).sync(),
      throwsSync('is not in the repository'),
    );

    Directory(p.join(dir.path, 'remote.git')).renameSync('${dir.path}/moved');
    file('laptop').writeAsStringSync('Offline\n');
    await expectLater(sync('laptop'), throwsSync('git fetch failed'));
    expect(file('laptop').readAsStringSync(), 'Offline\n');

    git('laptop', ['branch', '--unset-upstream']);
    await expectLater(provider('laptop').status(), throwsSync('no upstream'));
  });

  group('shared settings', () {
    File settings(String device) => file(device, 'tasukami.toml');
    GitSyncProvider provider(String device) => GitSyncProvider([
      file(device).path,
      file(device, 'DONE.txt').path,
    ], settings: settings(device).path);
    Future<void> sync(String device) async => expect(
      (await provider(device).sync()).state,
      SyncState.synced,
      reason: device,
    );
    String sent() => git('remote.git', ['show', 'main:tasukami.toml']);

    test('are merged by keys', () async {
      await sync('laptop');
      expect(settings('laptop').existsSync(), isFalse);

      settings('laptop').writeAsStringSync("[filters]\nNow = 'today'\n");
      expect((await provider('laptop').status()).state, SyncState.pending);
      await sync('laptop');
      await sync('phone');
      expect(
        settings('phone').readAsStringSync(),
        "[filters]\nNow = 'today'\n",
      );

      settings('laptop')
          .writeAsStringSync("[filters]\nNow = 'today'\nWork = '@work'\n");
      settings('phone').writeAsStringSync("[filters]\nNow = 'overdue'\n");
      file('phone').writeAsStringSync('One\nTwo\nPhone\n');
      await sync('laptop');
      await sync('phone');
      await sync('laptop');
      for (final device in ['laptop', 'phone']) {
        expect(
          settings(device).readAsStringSync(),
          "[filters]\nNow = 'overdue'\nWork = '@work'\n",
        );
        expect(file(device).readAsStringSync(), 'One\nTwo\nPhone\n');
        expect((await provider(device).status()).state, SyncState.synced);
      }
    });

    test('with a mistake are not sent, but tasks are', () async {
      const broken = "[filters]\nNow = 'today\n";
      settings('laptop').writeAsStringSync(broken);
      file('laptop').writeAsStringSync('One\nTwo\nLaptop\n');
      await sync('laptop');
      expect(settings('laptop').readAsStringSync(), broken);
      expect(git('remote.git', ['ls-tree', '--name-only', 'main']), 'TODO.txt');
      await sync('phone');
      expect(file('phone').readAsStringSync(), 'One\nTwo\nLaptop\n');

      // Others can create the same file.
      settings('phone').writeAsStringSync("[filters]\nWork = '@work'\n");
      await sync('phone');
      await sync('laptop');
      expect(sent(), "[filters]\nWork = '@work'");
      expect(
        settings('laptop').readAsStringSync(),
        "${broken}Work = '@work'\n",
      );
      final head = git('remote.git', ['rev-parse', 'main']);
      await sync('laptop');
      expect(git('remote.git', ['rev-parse', 'main']), head);

      settings('laptop')
          .writeAsStringSync("[filters]\nNow = 'today'\nWork = '@work'\n");
      await sync('laptop');
      await sync('phone');
      expect(
        settings('phone').readAsStringSync(),
        "[filters]\nNow = 'today'\nWork = '@work'\n",
      );
    });

    test('work with a version that does not know them', () async {
      settings('laptop').writeAsStringSync("[filters]\nNow = 'today'\n");
      await sync('laptop');
      file('phone').writeAsStringSync('One\nPhone\n');
      final old = GitSyncProvider([file('phone').path]);
      expect((await old.sync()).state, SyncState.synced);
      expect(settings('phone').readAsStringSync(), contains('today'));
      await sync('laptop');
      expect(file('laptop').readAsStringSync(), 'One\nPhone\n');
      expect(sent(), contains('today'));
    });
  });

  test('protects other files if there are no tasks anywhere', () async {
    git('laptop', ['mv', 'TODO.txt', 'notes']);
    git('laptop', ['commit', '--quiet', '-m', 'Notes']);
    git('laptop', ['push', '--quiet']);
    clone('tablet');
    file('laptop', 'notes').writeAsStringSync('laptop');
    git('laptop', ['commit', '--quiet', '-am', 'Change']);
    git('laptop', ['push', '--quiet']);

    file('tablet', 'notes').writeAsStringSync('tablet');
    await expectLater(sync('tablet'), throwsSync('changes of other files'));
    expect(file('tablet', 'notes').readAsStringSync(), 'tablet');
  });
}
