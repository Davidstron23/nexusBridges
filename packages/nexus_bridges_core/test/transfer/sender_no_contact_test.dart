import 'dart:async';

import 'package:nexus_bridges_core/src/identity/identity.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/transfer/transfer.dart';
import 'package:test/test.dart';

import '../server/api_server_harness.dart' show freePort;
import 'transfer_stacks_harness.dart';
import 'sender_support.dart';

void main() {
  group('E109 RF-140 no contact', () {
    test('nothing listening ends as no contact quickly', () async {
      final (a, b) = await pairOfStacks();
      final path = await a.sourceFile('informe.pdf', bytesOf(1024));
      final nobody = a.targetAt(
        hostC,
        await freePort(address: hostC),
        fingerprint: b.fingerprint,
      );
      final stopwatch = Stopwatch()..start();
      expect(await a.sendTo(nobody, path), SendStart.started);
      expect((await a.sentResult()).outcome, TransferOutcome.noContact);
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 5)));
      expect(b.handledTotal, 0);
    });

    test(
      'a server that never talks and a receiver that never answers end in 10 s',
      () async {
        final a = await TransferStack.start(name: 'A', address: hostA);
        final c = await TransferStack.start(name: 'C', address: hostC);
        final silent = await silentServer(hostB);
        final face = await TransferFace.start();
        face.handlers[ApiPaths.transferOffer] = (_) => face.hold();
        final quiet = DeviceIdentity.generate();
        await a.trust(quiet, name: 'Quiet');
        await c.trust(face.identity, name: 'Face');
        final toSilent = a.targetAt(
          hostB,
          silent.port,
          fingerprint: quiet.fingerprint,
        );
        final toFace = c.targetAt(
          face.address,
          face.port,
          fingerprint: face.fingerprint,
        );
        final pathA = await a.sourceFile('informe.pdf', bytesOf(1024));
        final pathC = await c.sourceFile('informe.pdf', bytesOf(1024));
        expect(await a.sendTo(toSilent, pathA), SendStart.started);
        expect(await c.sendTo(toFace, pathC), SendStart.started);
        await a.phase(OutgoingPhase.requesting);
        final sinceA = Stopwatch()..start();
        await c.phase(OutgoingPhase.requesting);
        final sinceC = Stopwatch()..start();
        final results = await Future.wait([
          a.sentResult(limit: const Duration(seconds: 14)),
          c.sentResult(limit: const Duration(seconds: 14)),
        ]);
        for (final result in results) {
          expect(result.outcome, TransferOutcome.noContact);
        }
        expect(sinceA.elapsed, lessThan(const Duration(seconds: 11)));
        expect(sinceC.elapsed, lessThan(const Duration(seconds: 11)));
        expect(sinceA.elapsed, greaterThan(const Duration(milliseconds: 9500)));
        await eventually(() => face.count(ApiPaths.transferCancel) == 1);
        final offer = face.bodiesOn(ApiPaths.transferOffer).single;
        expect(face.bodiesOn(ApiPaths.transferCancel).single, {
          'transfer': offer['transfer'],
          'reason': 'no_contact',
        });
      },
      retry: 2,
      timeout: const Timeout(Duration(seconds: 45)),
    );
  });
}
