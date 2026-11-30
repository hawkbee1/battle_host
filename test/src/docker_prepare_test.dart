import 'dart:io';

import 'package:test/test.dart';

/// The names of the packages [pubspec] lists under `dependencies:`, and
/// under `dev_dependencies:` when [dev] is true.
Set<String> _dependencies(File pubspec, {bool dev = false}) {
  final names = <String>{};
  String? section;
  for (final line in pubspec.readAsLinesSync()) {
    if (RegExp(r'^\S').hasMatch(line)) section = line.trim();
    final match = RegExp(r'^  (\w+):').firstMatch(line);
    if (match != null &&
        (section == 'dependencies:' ||
            (dev && section == 'dev_dependencies:'))) {
      names.add(match.group(1)!);
    }
  }
  return names;
}

void main() {
  test('docker/prepare.sh stages every workspace package the host needs: '
      'its dependencies and battle_client, transitively', () {
    final script = File('docker/prepare.sh').readAsStringSync();
    final members = RegExp(
      r'^members=\(([^)]*)\)',
      multiLine: true,
    ).firstMatch(script)!.group(1)!.split(' ').toSet();
    bool inWorkspace(String name) => File('../$name/pubspec.yaml').existsSync();
    final needed = <String>{'battle_host'};
    final queue = [
      for (final name in _dependencies(File('pubspec.yaml'), dev: true))
        if (inWorkspace(name)) name,
    ];
    while (queue.isNotEmpty) {
      final name = queue.removeLast();
      if (!needed.add(name)) continue;
      queue.addAll(
        _dependencies(File('../$name/pubspec.yaml')).where(inWorkspace),
      );
    }

    expect(members, containsAll(needed));
  });
}
