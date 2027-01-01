@TestOn('vm')
library;

import 'package:tasukami_git/backend_checks.dart';
import 'package:tasukami_git/tasukami_git.dart';
import 'package:test/test.dart';

void main() {
  gitBackendChecks.forEach(
    (name, check) => test(name, () => check(ProgramBackend())),
  );
}
