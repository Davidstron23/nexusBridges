import 'package:nexus_bridges_core/src/node/node.dart';
import 'package:nexus_bridges_core/src/pairing_flow/pairing_flow.dart'
    show PairStart;
import 'package:nexus_bridges_core/src/protocol/protocol.dart' show ApiPaths;
import 'package:test/test.dart';

import 'two_nodes_harness.dart';

void main() {
  group('requests only when the user asks (C54 at node level, RF-69, '
      'SEC-15)', () {
    test('a node that sees a peer for more than 15 s through interface '
        'changes, paired changes, checks and ticks never sends a pairing '
        'request on its own', () async {
      late TestNode a;
      CountingPeer? peer;
      for (var attempt = 0; attempt < 5 && peer == null; attempt++) {
        final port = await freePort();
        a = await TestNode.create('Desk PC', hostA);
        a
          ..port = port
          ..pollInterval = fastPoll;
        if (!await a.launch()) {
          await a.node.shutdown();
          continue;
        }
        peer = await CountingPeer.start(address: hostB, port: port);
        if (peer == null) await a.node.shutdown();
      }
      final counting = peer!;
      await a.inZone(
        () => a.node.decideNetwork(otherNetwork, NetworkDecision.trusted),
      );
      bool seesPeer() => a.state.devices.any(
        (d) => d.info.fingerprint == counting.fingerprint,
      );
      Future<void> findPeer() async {
        for (var i = 0; i < 5 && !seesPeer(); i++) {
          await a.inZone(() => a.node.rescan());
          await pause(const Duration(milliseconds: 100));
        }
        await eventually(seesPeer, reason: 'A sees the peer');
      }

      await findPeer();
      final watch = Stopwatch()..start();

      expect(
        counting.coordinator.tryPair(counting.targetOf(a)),
        PairStart.started,
      );
      await a.until((s) => s.pairing?.phase == PairingPhase.comparing);
      await eventually(
        () => counting.coordinator.view?.phase == PairingPhase.comparing,
        reason: 'peer comparing',
      );
      counting.coordinator.answerAsInitiator(matches: true);
      a.zone.run(() => a.node.answerRequest(ReceiverAnswer.matches));
      await a.until(
        (s) => s.entries.any(
          (e) => e.fingerprint == counting.fingerprint && e.paired,
        ),
        reason: 'A paired with the peer',
      );
      await counting.trustSettled();
      await a.inZone(() => a.node.answerMine(counting.fingerprint, mine: true));
      await eventually(
        () => counting.handledOn(ApiPaths.pairStatus) >= 1,
        reason: 'first status check',
      );

      a.adapters = [adapterOn(otherNetwork)];
      await eventually(() => !seesPeer(), reason: 'peer dropped by the move');
      a.adapters = [adapterOn(homeNetwork)];
      await pause();
      await findPeer();

      await a.inZone(() => a.node.setMine(counting.fingerprint, mine: false));
      final checks = counting.handledOn(ApiPaths.pairStatus);
      a.advance(const Duration(minutes: 6));
      await eventually(() => !seesPeer(), reason: 'peer expired');
      await findPeer();
      await eventually(
        () => counting.handledOn(ApiPaths.pairStatus) > checks,
        reason: 'status check after five minutes',
      );

      await a.inZone(() => a.node.unpair(counting.fingerprint));
      await eventually(
        () => counting.handledOn(ApiPaths.unpair) == 1,
        reason: 'unpair notice',
      );
      final remaining = const Duration(seconds: 15) - watch.elapsed;
      if (remaining > Duration.zero) {
        await pause(remaining + const Duration(milliseconds: 100));
      }
      expect(watch.elapsed, greaterThanOrEqualTo(const Duration(seconds: 15)));

      for (final path in [
        ApiPaths.pairStart,
        ApiPaths.pairReveal,
        ApiPaths.pairWait,
        ApiPaths.pairConfirm,
        ApiPaths.pairCancel,
      ]) {
        expect(counting.handledOn(path), 0, reason: path);
      }
      expect(counting.handledOn(ApiPaths.unpair), 1);
    }, timeout: twoNodesTimeout);
  });
}
