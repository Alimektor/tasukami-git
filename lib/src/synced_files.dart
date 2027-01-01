import 'package:path/path.dart' as p;
import 'package:tasukami_core/tasukami_core_io.dart';
import 'package:tasukami_git/src/git.dart';
import 'package:tasukami_git/src/merge_tasks.dart';

/// Files with tasks and shared settings inside a repository.
class SyncedFiles {
  /// Stores by names relative to the repository, always with "/".
  final Map<String, FileTaskStore> stores;

  /// The name of the file with settings, one of [stores], or `null`.
  final String? settings;

  const SyncedFiles._(this.stores, this.settings);

  /// Finds [paths] and [settings] in the directory [root].
  ///
  /// Throws a [SyncException] with the text from [explain] if one of them is
  /// in another place.
  static Future<SyncedFiles> find(
    String root,
    List<String> paths, {
    String? settings,
    required String Function(String path) explain,
  }) async {
    final stores = <String, FileTaskStore>{};
    String? settingsName;
    for (final path in [...paths, ?settings]) {
      final file = await resolveFile(path);
      if (file == null || !p.isWithin(root, file)) {
        throw SyncException(explain(path));
      }
      final name = p.split(p.relative(file, from: root)).join('/');
      stores[name] = FileTaskStore.fromPath(file);
      if (path == settings) settingsName = name;
    }
    return SyncedFiles._(stores, settingsName);
  }

  /// Returns the real directory of a file, which can be a link.
  static Future<String> directoryOf(String path) async {
    final file = await resolveFile(path);
    if (file == null) {
      throw SyncException('There is no directory ${p.dirname(path)}');
    }
    return p.dirname(file);
  }

  /// Merges the file with this [name]: settings by keys, tasks by lines.
  ///
  /// The result is not valid if settings have a mistake.
  ({String text, bool isValid}) merge(
    String name, {
    required String base,
    required String ours,
    required String theirs,
  }) {
    if (name == settings) {
      final result = mergeSettings(base: base, ours: ours, theirs: theirs);
      return (text: result.text, isValid: result.isValid);
    }
    return (
      text: mergeTasks(base: base, ours: ours, theirs: theirs),
      isValid: true,
    );
  }
}

/// A file to write: the text that was read and the new one, which is only for
/// this device if it is not [isSent].
typedef FileChange = ({
  String name,
  FileTaskStore store,
  String? previous,
  String next,
  bool isSent,
});
