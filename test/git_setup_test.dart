@TestOn('vm')
library;

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:tasukami_core/tasukami_core.dart';
import 'package:tasukami_git/tasukami_git.dart';
import 'package:test/test.dart';

void main() {
  late Directory dir;

  String git(String directory, List<String> arguments) {
    final result = Process.runSync('git', [
      '-c',
      'user.name=Test',
      '-c',
      'user.email=test@example.com',
      '-c',
      'commit.gpgSign=false',
      ...arguments,
    ], workingDirectory: p.join(dir.path, directory));
    if (result.exitCode != 0) fail('git $arguments: ${result.stderr}');
    return '${result.stdout}'.trim();
  }

  File file(String name, [String directory = 'tasks']) =>
      File(p.join(dir.path, directory, name));
  String get(String name) => file(name).readAsStringSync();
  List<String> names() => [
    for (final entity in Directory(p.join(dir.path, 'tasks')).listSync())
      p.basename(entity.path),
  ]..sort();

  late List<String> paths;
  late String remote;
  GitSetup setup() => GitSetup(
    paths,
    ignored: [file('config.toml').path],
    message: 'Start',
    // Settings of the user must not change results.
    environment: {'GIT_CONFIG_GLOBAL': file('gitconfig', '').path},
  );

  /// Adds files to the remote repository from another device.
  void send(Map<String, String> files) {
    git('', ['clone', '--quiet', 'remote.git', 'other']);
    git('other', ['checkout', '--quiet', '-B', 'main']);
    files.forEach((name, text) {
      file(name, 'other')
        ..createSync(recursive: true)
        ..writeAsStringSync(text);
    });
    git('other', ['add', '.']);
    git('other', ['commit', '--quiet', '-m', 'Other']);
    git('other', ['push', '--quiet', '-u', 'origin', 'main']);
  }

  Matcher throwsSync(String text) => throwsA(
    isA<SyncException>().having((e) => e.message, 'message', contains(text)),
  );

  /// Checks that the usual synchronization works after the setup.
  Future<void> expectSynced() async {
    expect(await setup().isConfigured(), isTrue);
    final provider = GitSyncProvider(paths);
    expect((await provider.status()).state, SyncState.synced);
    expect((await provider.sync()).state, SyncState.synced);
    expect(git('tasks', ['status', '--porcelain']), isEmpty);
  }

  setUp(() {
    dir = Directory.systemTemp.createTempSync('tasukami_git_');
    git('', ['init', '--quiet', '--bare', '-b', 'main', 'remote.git']);
    Directory(p.join(dir.path, 'tasks')).createSync();
    paths = [file('TODO.txt').path, file('DONE.txt').path];
    remote = p.join(dir.path, 'remote.git');
    file('config.toml').writeAsStringSync('mine');
    file('gitconfig', '').writeAsStringSync(
      '[user]\nuseConfigOnly = true\nname = Global\nemail = global@example.com\n',
    );
  });
  tearDown(() => dir.deleteSync(recursive: true));

  test('sends tasks to an empty repository', () async {
    file('TODO.txt').writeAsStringSync('One\n');
    expect(await setup().isConfigured(), isFalse);
    expect(await setup().address(), isNull);

    final state = await setup().inspect(remote);
    expect(state.isRemoteEmpty, isTrue);
    expect(state.needsChoice, isFalse);
    expect(state.files.first.localTasks, 1);
    expect(names(), ['TODO.txt', 'config.toml'], reason: 'nothing is changed');

    expect(await setup().connect(state), isEmpty);
    expect(git('remote.git', ['show', 'main:TODO.txt']), 'One');
    // Settings are not sent, and other programs do not see them.
    expect(git('remote.git', ['ls-tree', '--name-only', 'main']), 'TODO.txt');
    expect(git('remote.git', ['log', '--format=%s', 'main']), 'Start');
    await expectSynced();
  });

  test('saves the author if Git does not know it', () async {
    file('TODO.txt').writeAsStringSync('One\n');
    expect((await setup().inspect(remote)).needsAuthor, isFalse);
    file('gitconfig', '').writeAsStringSync('[user]\nuseConfigOnly = true\n');
    final state = await setup().inspect(remote);
    expect(state.needsAuthor, isTrue);
    await expectLater(setup().connect(state), throwsSync('needs a name'));

    const author = (name: 'Me', email: 'me@example.com');
    await setup().connect(state, author: author);
    expect(
      git('remote.git', ['log', '--format=%an %ae', 'main']),
      'Me me@example.com',
    );
    expect(git('tasks', ['config', '--local', 'user.name']), 'Me');
    await expectSynced();
  });

  test('starts a new list', () async {
    await setup().connect(await setup().inspect(remote));
    expect(get('TODO.txt'), '');
    await expectSynced();
  });

  test('receives tasks and other files', () async {
    send({'TODO.txt': 'One\n', 'DONE.txt': 'x Zero\n', 'bin/run.sh': 'run'});
    final state = await setup().inspect(remote);
    expect(state.needsChoice, isFalse);
    expect(state.files.map((file) => file.remoteTasks), [1, 1]);

    expect(await setup().connect(state), isEmpty);
    expect(get('TODO.txt'), 'One\n');
    expect(get('DONE.txt'), 'x Zero\n');
    expect(get('bin/run.sh'), 'run');
    expect(git('remote.git', ['rev-list', '--count', 'main']), '1');
    await expectSynced();
  });

  test('uses tasks from the repository and keeps a copy', () async {
    send({'TODO.txt': 'One\nTwo\n'});
    file('TODO.txt').writeAsStringSync('One\nOld\n');
    file('TODO.txt.bak').writeAsStringSync('earlier');
    file('DONE.txt').writeAsStringSync('x Local\n');
    final state = await setup().inspect(remote);
    expect(state.needsChoice, isTrue);

    expect(await setup().connect(state), ['TODO.txt.1.bak']);
    expect(get('TODO.txt'), 'One\nTwo\n');
    expect(get('TODO.txt.1.bak'), 'One\nOld\n');
    expect(get('TODO.txt.bak'), 'earlier');
    // It was only here, so there is nothing to choose.
    expect(git('remote.git', ['show', 'main:DONE.txt']), 'x Local');
    await expectSynced();
  });

  test('merges tasks', () async {
    send({'TODO.txt': 'One\nTwo\n'});
    file('TODO.txt').writeAsStringSync('One\nThree\n');
    final state = await setup().inspect(remote);
    final backups = await setup().connect(state, source: TaskSource.merged);
    expect(backups, ['TODO.txt.bak']);
    expect(get('TODO.txt').trim().split('\n').toSet(), {'One', 'Two', 'Three'});
    expect(get('TODO.txt').trim().split('\n'), hasLength(3));
    await expectSynced();
  });

  test('sends an existing repository', () async {
    git('tasks', ['init', '--quiet', '-b', 'work']);
    file('TODO.txt').writeAsStringSync('One\n');
    git('tasks', ['add', 'TODO.txt']);
    await expectLater(setup().address(), throwsSync('Commit or unstage'));
    git('tasks', ['commit', '--quiet', '-m', 'Mine']);
    final state = await setup().inspect(remote);
    expect((state.hasRepository, state.branch), (true, 'work'));
    await setup().connect(state);
    expect(git('remote.git', ['log', '--format=%s', 'work']), 'Mine');
    await expectSynced();
  });

  test('finishes a connection of an empty repository', () async {
    send({'TODO.txt': 'One\n'});
    git('tasks', ['init', '--quiet', '-b', 'main']);
    git('tasks', ['remote', 'add', 'origin', remote]);
    expect(await setup().address(), remote);
    await expectLater(setup().inspect('/another'), throwsSync('already'));
    await setup().connect(await setup().inspect(remote));
    expect(get('TODO.txt'), 'One\n');
    await expectSynced();
  });

  test('changes nothing if it is impossible', () async {
    file('TODO.txt').writeAsStringSync('Mine\n');
    await expectLater(
      setup().inspect(p.join(dir.path, 'missing.git')),
      throwsSync('git ls-remote failed'),
    );
    for (final address in ['', '--upload-pack=x', 'a b']) {
      await expectLater(setup().inspect(address), throwsSync('Invalid'));
    }

    send({'TODO.txt': 'One\n', 'config.toml': 'other'});
    await expectLater(setup().inspect(remote), throwsSync('config.toml'));

    git('other', ['rm', '--quiet', 'config.toml', 'TODO.txt']);
    file('todo.txt', 'other').writeAsStringSync('One\n');
    git('other', ['add', '.']);
    git('other', ['commit', '--quiet', '-m', 'Rename']);
    git('other', ['push', '--quiet']);
    await expectLater(setup().inspect(remote), throwsSync('todo.txt instead'));

    expect(names(), ['TODO.txt', 'config.toml']);
    expect(get('TODO.txt'), 'Mine\n');
  });

  test('does not use a repository of the parent directory', () async {
    git('', ['init', '--quiet']);
    await expectLater(setup().address(), throwsSync('inside another'));
  });

  test('does not replace a repository with its own commits', () async {
    send({'TODO.txt': 'One\n'});
    git('tasks', ['init', '--quiet', '-b', 'main']);
    git('tasks', ['commit', '--quiet', '--allow-empty', '-m', 'Mine']);
    await expectLater(setup().inspect(remote), throwsSync('have commits'));
  });

  test('never removes a repository that Git can not read', () async {
    file('TODO.txt').writeAsStringSync('One\n');
    git('tasks', ['init', '--quiet', '-b', 'main']);
    git('tasks', ['add', '.']);
    git('tasks', ['commit', '--quiet', '-m', 'Only here']);
    final commit = git('tasks', ['rev-parse', 'HEAD']);

    for (final (name, text, message) in [
      // Made by a newer version of Git.
      ('config', '[core]\nrepositoryformatversion = 9\n', 'version'),
      // Damaged: Git does not see that this is a repository.
      ('HEAD', '', 'can not read'),
    ]) {
      final broken = file('.git/$name');
      final previous = broken.readAsStringSync();
      broken.writeAsStringSync(text);
      await expectLater(() async {
        await setup().connect(await setup().inspect(remote));
      }(), throwsSync(message));
      expect(broken.existsSync(), isTrue, reason: name);
      broken.writeAsStringSync(previous);
      expect(git('tasks', ['rev-parse', 'HEAD']), commit);
    }
  });

  test('removes a new repository after an error', () async {
    file('TODO.txt').writeAsStringSync('Mine\n');
    final state = await setup().inspect(remote);
    final hook = File(p.join(remote, 'hooks', 'pre-receive'))
      ..createSync(recursive: true)
      ..writeAsStringSync('#!/bin/sh\nexit 1\n');
    Process.runSync('chmod', ['+x', hook.path]);
    await expectLater(setup().connect(state), throwsSync('git push failed'));
    expect(names(), ['TODO.txt', 'config.toml']);

    hook.deleteSync();
    send({'TODO.txt': 'Other\n'});
    await expectLater(setup().connect(state), throwsSync('has been changed'));
    expect(names(), ['TODO.txt', 'config.toml']);
    expect(get('TODO.txt'), 'Mine\n');
  }, testOn: '!windows');

  group('shared settings', () {
    GitSetup setup() => GitSetup(
      paths,
      settings: file('tasukami.toml').path,
      ignored: [file('config.toml').path],
      message: 'Start',
      environment: {'GIT_CONFIG_GLOBAL': file('gitconfig', '').path},
    );
    const author = (name: 'Me', email: 'me@example.com');

    test('are merged, and the repository is more important', () async {
      send({
        'TODO.txt': 'One\n',
        'tasukami.toml': "[filters]\nA = 'theirs'\nB = 'b'\n",
      });
      file('TODO.txt').writeAsStringSync('One\n');
      file('tasukami.toml')
          .writeAsStringSync("[filters]\nA = 'ours'\nC = 'c'\n");
      final state = await setup().inspect(remote);
      expect(state.hasSettings, isTrue);
      expect(
        state.files.map((file) => file.name),
        isNot(contains('tasukami.toml')),
      );
      expect(state.needsChoice, isFalse);
      final backups = await setup().connect(state, author: author);
      expect(backups, ['tasukami.toml.bak']);
      const merged = "[filters]\nA = 'theirs'\nB = 'b'\nC = 'c'\n";
      expect(get('tasukami.toml'), merged);
      expect(git('remote.git', ['show', 'main:tasukami.toml']), merged.trim());
      expect(git('tasks', ['status', '--porcelain']), isEmpty);
    });

    test('are not created, and are not sent with a mistake', () async {
      file('TODO.txt').writeAsStringSync('One\n');
      expect((await setup().inspect(remote)).hasSettings, isFalse);
      file('tasukami.toml').writeAsStringSync('[filters\n');
      final state = await setup().inspect(remote);
      expect(state.hasSettings, isTrue);
      await setup().connect(state, author: author);
      expect(get('tasukami.toml'), '[filters\n');
      expect(
        git('remote.git', ['ls-tree', '--name-only', 'main']).split('\n'),
        isNot(contains('tasukami.toml')),
      );
    });
  });
}
