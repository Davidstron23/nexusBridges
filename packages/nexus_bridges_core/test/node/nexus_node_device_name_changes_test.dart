import 'dart:async';

import 'package:nexus_bridges_core/src/protocol/protocol.dart' show Limits;
import 'package:test/test.dart';

import '../support/infra.dart' show withQuickScan;
import 'device_name_support.dart';
import 'two_nodes_harness.dart';

void _followRealTime(TestNode node) {
  final base = node.elapsed;
  final watch = Stopwatch()..start();
  final timer = Timer.periodic(const Duration(milliseconds: 10), (_) {
    node.elapsed = base + watch.elapsed;
  });
  addTearDown(timer.cancel);
}

Future<void> _scannedBy(TestNode scanner, TestNode other) async {
  for (var attempt = 0; attempt < 5; attempt++) {
    await withQuickScan(
      scanner.port,
      () => scanner.inZone(() => scanner.node.rescan()),
    );
    final watch = Stopwatch()..start();
    while (watch.elapsed < const Duration(seconds: 3)) {
      if (scanner.sees(other) && other.sees(scanner)) return;
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }
  fail('${scanner.deviceName} could not find ${other.deviceName}');
}

void main() {
  group('E809: two changes in a row and manual search (RF-507, clarify '
      'point 6)', () {
    test('two changes 2 s apart: B shows the second one about 5 s after it '
        '(the second hello of A at 5 s plus the HTTPS check)', () async {
      final (a, b) = await twoNodes(nameA: 'Desk PC', nameB: 'Laptop');
      await meet(a, b);
      await relayHellos(a, b);
      _followRealTime(b);

      final first = Stopwatch()..start();
      await rename(a, 'Name One');
      await timeUntil(
        () => showsName(b, a, 'Name One'),
        since: first,
        reason: 'B shows Name One',
      );
      while (first.elapsed < const Duration(seconds: 2)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final second = Stopwatch()..start();
      await rename(a, 'Name Two');
      final took = await timeUntil(
        () => showsName(b, a, 'Name Two'),
        since: second,
        reason: 'B shows Name Two',
      );

      printOnFailure('second name seen after $took');
      expect(
        took,
        lessThanOrEqualTo(fiveSeconds + const Duration(milliseconds: 750)),
      );
    }, timeout: twoNodesTimeout);

    test(
      'B knows A only through the manual search of A (no multicast, the '
      'subnet hosts of the harness): B shows the new name of A within 5 s',
      () async {
        final (a, b) = await twoNodes(nameA: 'Desk PC', nameB: 'Laptop');
        await _scannedBy(a, b);

        final watch = Stopwatch()..start();
        await rename(a, 'PC David');
        final took = await timeUntil(
          () => showsName(b, a, 'PC David'),
          since: watch,
          reason: 'B shows PC David',
        );

        expect(took, lessThanOrEqualTo(fiveSeconds));
        expect(a.timers.createdBy('presentNow'), greaterThan(0));
      },
      timeout: twoNodesTimeout,
    );

    test('two changes 2 s apart with no multicast (B knows A only through the '
        'manual search of A): B shows the second one within 5 s', () async {
      final (a, b) = await twoNodes(nameA: 'Desk PC', nameB: 'Laptop');
      await _scannedBy(a, b);
      _followRealTime(b);

      final first = Stopwatch()..start();
      await rename(a, 'Name One');
      await timeUntil(
        () => showsName(b, a, 'Name One'),
        since: first,
        reason: 'B shows Name One',
      );
      while (first.elapsed < const Duration(seconds: 2)) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final second = Stopwatch()..start();
      await rename(a, 'Name Two');
      final took = await timeUntil(
        () => showsName(b, a, 'Name Two'),
        since: second,
        reason: 'B shows Name Two (it still shows ${nameIn(b, a)})',
      );

      expect(
        took,
        lessThanOrEqualTo(fiveSeconds + const Duration(milliseconds: 750)),
      );
    }, timeout: twoNodesTimeout);
    test(
      'a change while a periodic presentation of A to B is in flight (A '
      'knows B only through its manual search, no multicast, presentations '
      'every 10 s as in production): B shows the new name within 5 s',
      () async {
        final (a, b) = await twoNodes(
          nameA: 'Desk PC',
          nameB: 'Laptop',
          present: Limits.announceInterval,
        );
        await _scannedBy(a, b);
        _followRealTime(b);

        for (var attempt = 0; attempt < 3; attempt++) {
          final name = 'Renamed $attempt';
          final inFlight = Stopwatch()..start();
          while (!a.timers.active.any((t) => t.contains('_presentToScanned'))) {
            if (inFlight.elapsed > const Duration(seconds: 25)) {
              fail('no periodic presentation of A to B started');
            }
            await Future<void>.delayed(const Duration(milliseconds: 1));
          }
          final presentedBefore = a.timers.createdBy('presentNow');
          final watch = Stopwatch()..start();
          final renamed = rename(a, name);
          await renamed;
          final skipped = a.timers.createdBy('presentNow') == presentedBefore;
          if (!skipped) {
            await timeUntil(
              () => showsName(b, a, name),
              since: watch,
              reason: 'B shows $name',
            );
            await pause(const Duration(seconds: 1));
            continue;
          }
          final took = await timeUntil(
            () => showsName(b, a, name),
            since: watch,
            reason: 'B shows $name after a skipped presentNow',
          );
          expect(
            took,
            lessThanOrEqualTo(fiveSeconds),
            reason:
                'presentNow skipped B because a register was in flight; B '
                'showed the new name only after $took',
          );
          return;
        }
        markTestSkipped('the in-flight window was not hit in 3 attempts');
      },
      timeout: const Timeout(Duration(minutes: 3)),
    );
  });
}
