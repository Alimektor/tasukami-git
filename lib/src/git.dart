import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:tasukami_core/tasukami_core.dart';

typedef GitResult = ({int exitCode, String output, String error});

/// Runs the `git` program.
class Git {
  /// How long one command can work.
  final Duration timeout;

  /// Added to variables of the current process.
  final Map<String, String> environment;

  const Git(this.timeout, {this.environment = const {}});

  /// Returns the output, or throws a [SyncException] if the command failed.
  ///
  /// Throws a [FormatException] if the output is not in UTF-8 and [isStrict].
  /// Otherwise wrong bytes are replaced, so it is only for messages and names.
  Future<String> output(
    String directory,
    List<String> arguments, {
    String? index,
    String input = '',
    bool isStrict = false,
  }) async {
    final result = await run(
      directory,
      arguments,
      index: index,
      input: input,
      isStrict: isStrict,
    );
    if (result.exitCode != 0) throw failure(arguments.first, result);
    return result.output;
  }

  static SyncException failure(String command, GitResult result) {
    final error = result.error.trim();
    return SyncException(
      'git $command failed: '
      '${error.isEmpty ? result.output.trim() : error}',
    );
  }

  Future<GitResult> run(
    String directory,
    List<String> arguments, {
    String? index,
    String input = '',
    bool isStrict = false,
  }) async {
    final Process process;
    try {
      process = await Process.start(
        'git',
        ['-c', 'core.quotePath=false', ...arguments],
        workingDirectory: directory,
        // Do not wait for a password that can not be typed.
        environment: {
          ...environment,
          'GIT_TERMINAL_PROMPT': '0',
          'LC_ALL': 'C',
          'GIT_INDEX_FILE': ?index,
        },
      );
    } on ProcessException catch (error) {
      throw SyncException('Can not run git', cause: error);
    }
    const decoder = Utf8Decoder(allowMalformed: true);
    // Decoded at the end, when somebody waits for a possible error.
    final output = process.stdout.fold(
      BytesBuilder(copy: false),
      (bytes, part) => bytes..add(part),
    );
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
    final bytes = (await output).takeBytes();
    return (
      exitCode: exitCode,
      output: isStrict ? utf8.decode(bytes) : decoder.convert(bytes),
      error: await error,
    );
  }
}

/// Returns the real path of a file, which can be a link to a repository.
///
/// The file can be missing. If there is no directory, returns `null`.
Future<String?> resolveFile(String path) async {
  if (await File(path).exists()) return File(path).resolveSymbolicLinks();
  final parent = Directory(p.dirname(p.absolute(path)));
  if (!await parent.exists()) return null;
  return p.join(await parent.resolveSymbolicLinks(), p.basename(path));
}

/// Calls [action] with a path to a temporary index.
Future<T> withIndex<T>(Future<T> Function(String path) action) =>
    withTemporaryDirectory((path) => action(p.join(path, 'index')));

Future<T> withTemporaryDirectory<T>(
  Future<T> Function(String path) action,
) async {
  final directory = await Directory.systemTemp.createTemp('tasukami_git_');
  try {
    return await action(directory.path);
  } finally {
    await directory.delete(recursive: true);
  }
}
