import 'dart:async';

import 'package:nexus_bridges_core/src/outbox/outbox.dart';
import 'package:test/test.dart';

const String docA = r'C:\in\Informe.pdf';
const String docB = r'C:\in\notas.txt';
const String docC = r'C:\in\otro.txt';

Future<ElementProbe> _probe(String path) async =>
    const ElementProbe(kind: ElementKind.file, size: 1);

void main() {
  late SendTray tray;
  late int changes;
  late StreamSubscription<void> subscription;

  setUp(() async {
    tray = SendTray(probe: _probe);
    await tray.add([docA, docB]);
    changes = 0;
    subscription = tray.changes.listen((_) => changes++);
  });

  tearDown(() async {
    await subscription.cancel();
    await tray.close();
  });

  Future<void> flush() => pumpEventQueue(times: 20);

  group('Q-2: take empties the tray at once', () {
    test(
      'take returns every path, empties the tray and announces it once',
      () async {
        final batch = tray.take();
        await flush();

        expect(batch.paths, [docA, docB]);
        expect(batch.isEmpty, isFalse);
        expect(tray.paths, isEmpty);
        expect(tray.items, isEmpty);
        expect(changes, 1);
      },
    );

    test('a second take finds nothing and announces nothing', () async {
      tray.take();
      await flush();
      changes = 0;

      final again = tray.take();
      await flush();

      expect(again.isEmpty, isTrue);
      expect(again.paths, isEmpty);
      expect(changes, 0);
    });

    test('a path taken can be added again like a new one', () async {
      tray.take();

      expect(await tray.add([docA]), TrayAddResult.added);
      expect(tray.paths, [docA]);
    });
  });

  group('Q-2: restore puts a batch back', () {
    test(
      'restore returns the same items, with the same ids, to the front',
      () async {
        final before = tray.items;
        final batch = tray.take();
        await tray.add([docC]);

        tray.restore(batch);
        await flush();

        expect(tray.paths, [docA, docB, docC]);
        expect(tray.items.take(2).toList(), before);
      },
    );

    test('restore skips what was added again in the meantime', () async {
      final batch = tray.take();
      await tray.add([docB.toUpperCase()]);

      tray.restore(batch);

      expect(tray.paths, [docA, docB.toUpperCase()]);
    });

    test(
      'restoring an empty batch or one already back announces nothing',
      () async {
        final empty = SendTray(probe: _probe).take();
        final batch = tray.take();
        tray.restore(batch);
        await flush();
        changes = 0;

        tray.restore(empty);
        tray.restore(batch);
        await flush();

        expect(tray.paths, [docA, docB]);
        expect(changes, 0);
      },
    );
  });

  group('adding in batches', () {
    List<String> paths(int count) => [
      for (var i = 0; i < count; i++) 'C:\\lote\\f$i.bin',
    ];

    test('keeps the order although the probes end out of order, with a '
        'bounded number at once', () async {
      var running = 0;
      var peak = 0;
      final many = paths(100);
      final slow = SendTray(
        probe: (path) async {
          running++;
          if (running > peak) peak = running;
          await Future<void>.delayed(
            Duration(milliseconds: (100 - many.indexOf(path)) % 7),
          );
          running--;
          return const ElementProbe(kind: ElementKind.file);
        },
      );
      addTearDown(slow.close);

      expect(await slow.add(many), TrayAddResult.added);

      expect(slow.paths, many);
      expect(slow.items.map((item) => item.id), [
        for (var i = 1; i <= 100; i++) 't$i',
      ]);
      expect(peak, inInclusiveRange(2, 32));
    });

    test('a restore while the probes run does not duplicate entries', () async {
      final gate = Completer<void>();
      final held = SendTray(
        probe: (path) async {
          if (path == docC) await gate.future;
          return const ElementProbe(kind: ElementKind.file);
        },
      );
      addTearDown(held.close);
      await held.add([docA]);
      final batch = held.take();

      final adding = held.add([docA, docC]);
      await flush();
      held.restore(batch);
      gate.complete();

      expect(await adding, TrayAddResult.added);
      expect(held.paths, [docA, docC]);
    });

    test('an add made only of restored paths adds nothing', () async {
      final gate = Completer<void>();
      var hold = false;
      final held = SendTray(
        probe: (path) async {
          if (hold) await gate.future;
          return const ElementProbe(kind: ElementKind.file);
        },
      );
      addTearDown(held.close);
      await held.add([docA]);
      final batch = held.take();
      hold = true;

      final adding = held.add([docA]);
      await flush();
      held.restore(batch);
      gate.complete();

      expect(await adding, TrayAddResult.nothingNew);
      expect(held.paths, [docA]);
    });
  });
}
