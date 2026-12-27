import 'dart:io';
import 'dart:isolate';

const int _parts = 4;

Future<void> writeTexts(Map<String, String> files) => _inParts(
  files.entries.toList(),
  (entry) => File(entry.key).writeAsStringSync(entry.value),
);

Future<void> createFolders(Iterable<String> paths) =>
    _inParts(paths.toList(), (path) => Directory(path).createSync());

Future<void> _inParts<T>(List<T> items, void Function(T item) make) =>
    Future.wait([
      for (var part = 0; part < _parts; part++) _makePart(items, make, part),
    ]);

Future<void> _makePart<T>(
  List<T> items,
  void Function(T item) make,
  int part,
) => Isolate.run(() {
  for (var i = part; i < items.length; i += _parts) {
    make(items[i]);
  }
});
