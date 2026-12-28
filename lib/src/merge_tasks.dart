/// Merges changes made in [ours] and [theirs] since [base].
///
/// Unlike in Git, lines are independent tasks, so there are no conflicts:
///
/// - Tasks added, changed or removed on one side are added, changed or removed
///   in the result.
/// - The same change on both sides is made once.
/// - If a task was changed differently, both versions are kept. If it was
///   changed on one side and removed on the other, the changed one is kept.
///
/// The order, empty lines and line breaks are taken from [ours], if it was
/// changed.
String mergeTasks({
  required String base,
  required String ours,
  required String theirs,
}) {
  // Unchanged text is returned exactly as it is.
  if (theirs == base || theirs == ours) return ours;
  if (ours == base) return theirs;

  final baseCounts = _count(_linesOf(base));
  final ourLines = _linesOf(ours);
  final theirLines = _linesOf(theirs);
  final ourCounts = _count(ourLines);
  final theirCounts = _count(theirLines);

  // How many copies of a line must be in the result.
  int countOf(String line) {
    final before = baseCounts[line] ?? 0;
    final our = ourCounts[line] ?? 0;
    final their = theirCounts[line] ?? 0;
    if (our >= before && their >= before) return our > their ? our : their;
    if (our <= before && their <= before) return our < their ? our : their;
    return our + their - before;
  }

  final result = <String>[];
  final written = <String, int>{};
  for (final line in ourLines) {
    if (line.trim().isNotEmpty) {
      final count = written[line] ?? 0;
      if (count >= countOf(line)) continue;
      written[line] = count + 1;
    }
    result.add(line);
  }

  // New lines are placed after the same line as in theirs, so a changed task
  // stays in its place.
  final seen = <String, int>{};
  var position = 0;
  for (final line in theirLines) {
    if (line.trim().isEmpty) continue;
    final count = seen[line] = (seen[line] ?? 0) + 1;
    if (count > countOf(line)) continue; // Removed in ours.
    if (count > (written[line] ?? 0)) {
      result.insert(position, line);
      written[line] = count;
      position++;
      continue;
    }
    final index = result.indexOf(line, position);
    if (index != -1) position = index + 1;
  }

  if (result.isEmpty) return '';
  final lineBreak = ours.contains('\r\n') ? '\r\n' : '\n';
  return '${result.join(lineBreak)}$lineBreak';
}

List<String> _linesOf(String text) {
  final lines = text.split(RegExp(r'\r\n|\n'));
  if (lines.last.isEmpty) lines.removeLast();
  return lines;
}

Map<String, int> _count(List<String> lines) {
  final counts = <String, int>{};
  for (final line in lines) {
    counts[line] = (counts[line] ?? 0) + 1;
  }
  return counts;
}
