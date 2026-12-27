import 'package:nexus_bridges_core/src/pairing_flow/pairing_flow.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:test/test.dart';

import 'initiator_harness.dart';
import 'initiator_support.dart';

void main() {
  setUpAll(prepareInitiatorIdentities);

  group('lost receiver (C48, RF-91)', () {
    test(
      'receiver server closes with the code on screen: initiator lost',
      () async {
        final (a, b) = await twoStacks();
        var heldWaits = 0;
        b.wrappers[ApiPaths.pairWait] = (call, inner) async {
          heldWaits++;
          try {
            return await inner(call);
          } finally {
            heldWaits--;
          }
        };
        await begin(a, b);
        final stopwatch = Stopwatch()..start();
        await b.server.close();
        await waitUntil(
          () => a.view?.outcome == PairingOutcome.lost,
          limit: const Duration(seconds: 11),
          reason: 'initiator lost',
        );
        expect(stopwatch.elapsed, lessThan(const Duration(seconds: 11)));
        expect(a.coordinator.busy, isFalse);
        await waitUntil(() => heldWaits == 0, reason: 'no wait held by B');
        b.clock.advance(const Duration(seconds: 11));
        await outcomeOf(b, PairingOutcome.lost);
        expect(a.paired.devices, isEmpty);
      },
    );

    test(
      'receiver that never answers a wait: lost after 10 s, not before',
      () async {
        final a = await stackA();
        final fake = await fakeB();
        fake.handlers[ApiPaths.pairWait] = (_) => fake.hang();
        await fakeComparing(a, fake);
        final stopwatch = Stopwatch()..start();
        await waitUntil(
          () => a.view?.outcome == PairingOutcome.lost,
          limit: const Duration(seconds: 13),
          reason: 'initiator lost',
        );
        expect(stopwatch.elapsed, greaterThan(const Duration(seconds: 9)));
        expect(
          stopwatch.elapsed,
          lessThan(const Duration(milliseconds: 11500)),
        );
        expect(fake.count(ApiPaths.pairWait), 1);
      },
      timeout: const Timeout(Duration(seconds: 40)),
    );
  });

  group('interface down (C49, RF-92)', () {
    test('interfacesChanged without the interface while comparing: '
        'networkChanged at once and one best-effort cancel (Q-3)', () async {
      final (a, b) = await twoStacks();
      await begin(a, b);
      a.coordinator.interfacesChanged({'some-other#10.0.0.1'});
      expect(a.view!.outcome, PairingOutcome.networkChanged);
      expect(a.coordinator.busy, isFalse);
      await outcomeOf(b, PairingOutcome.cancelledByPeer);
      await pause();
      expect(b.handledOn(ApiPaths.pairCancel), 1);
      expect(
        b.calls[ApiPaths.pairCancel]!.single.json,
        containsPair('reason', 'cancelled'),
      );
      expect(b.coordinator.busy, isFalse);
    });

    test(
      'interfacesChanged that keeps the interface changes nothing',
      () async {
        final (a, b) = await twoStacks();
        await begin(a, b);
        a.coordinator.interfacesChanged({a.iface.id, 'other#10.0.0.1'});
        expect(a.view!.phase, PairingPhase.comparing);
        expect(a.coordinator.busy, isTrue);
      },
    );

    test('interfacesChanged while connecting: networkChanged', () async {
      final a = await stackA();
      final fake = await fakeB();
      fake.handlers[ApiPaths.pairStart] = (_) => fake.hang();
      a.coordinator.tryPair(fakeTarget(a, fake));
      a.coordinator.interfacesChanged(const {});
      expect(a.view!.outcome, PairingOutcome.networkChanged);
      await pause();
      expect(fake.count(ApiPaths.pairReveal), 0);
    });

    test(
      'the network does not cancel a save in progress (correction 16)',
      () async {
        final (a, b) = await twoStacks();
        lockExclusively(a.pairedFile);
        await begin(a, b);
        b.coordinator.answerAsReceiver(ReceiverAnswer.matches);
        a.coordinator.answerAsInitiator(matches: true);
        await waitUntil(() => a.storeHasTemporaryFile, reason: 'save started');
        a.coordinator.interfacesChanged(const {});
        expect(a.view!.outcome, isNull);
        await outcomeOf(a, PairingOutcome.notSaved);
        expect(a.paired.isPaired(b.fingerprint), isFalse);
        expect(a.completions, isEmpty);
        expect(b.paired.isPaired(a.fingerprint), isTrue);
      },
    );
  });

  group('saving fails (C51, C94, RF-94)', () {
    test('receiver cannot save: receiver notSaved, initiator cancelledByPeer, nothing saved', () async {
      final (a, b) = await twoStacks();
      await b.breakStore();
      await begin(a, b);
      b.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      a.coordinator.answerAsInitiator(matches: true);
      await outcomeOf(b, PairingOutcome.notSaved);
      await outcomeOf(a, PairingOutcome.cancelledByPeer);
      expect(a.paired.devices, isEmpty);
      expect(b.paired.devices, isEmpty);
      expect(a.completions, isEmpty);
    });

    test('initiator cannot save: initiator notSaved, receiver saved (asymmetry R23)', () async {
      final (a, b) = await twoStacks();
      await a.breakStore();
      await begin(a, b);
      b.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      a.coordinator.answerAsInitiator(matches: true);
      await outcomeOf(a, PairingOutcome.notSaved);
      expect(a.paired.devices, isEmpty);
      expect(a.completions, isEmpty);
      expect(a.coordinator.busy, isFalse);
      await waitUntil(() => a.events.isNotEmpty);
      expect((a.events.single as PairingNotSaved).fingerprint, b.fingerprint);
      await waitUntil(() => b.paired.isPaired(a.fingerprint));
      expectCleanLogs(a);
    });

    test('initiator save refused because the receiver was ignored meanwhile: '
        'failed and a PairingFailed event (Q-9)', () async {
      final (a, b) = await twoStacks();
      await begin(a, b);
      await a.ignored.ignore(b.fingerprint, name: 'Stack B');
      b.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      a.coordinator.answerAsInitiator(matches: true);
      await outcomeOf(a, PairingOutcome.failed);
      expect(a.paired.isPaired(b.fingerprint), isFalse);
      expect(a.coordinator.busy, isFalse);
      await waitUntil(() => a.events.isNotEmpty);
      expect((a.events.single as PairingFailed).fingerprint, b.fingerprint);
    });

    test(
      'a not saved result of the initiator survives a new notice from '
      'another device: the view is replaced, the event stays (Q-9)',
      () async {
        final (a, b) = await twoStacks();
        await a.breakStore();
        await begin(a, b);
        b.coordinator.answerAsReceiver(ReceiverAnswer.matches);
        a.coordinator.answerAsInitiator(matches: true);
        await outcomeOf(a, PairingOutcome.notSaved);
        final c = await stackC();
        expect(c.coordinator.tryPair(c.targetOf(a)), PairStart.started);
        await waitUntil(
          () =>
              a.view?.phase == PairingPhase.comparing &&
              a.view?.role == PairingRole.receiver,
          reason: 'new notice on A',
        );
        expect(a.view!.peerFingerprint, c.fingerprint);
        expect(
          a.events.whereType<PairingNotSaved>().single.fingerprint,
          b.fingerprint,
        );
        c.coordinator.cancelAsInitiator();
      },
    );

    test('receiver save that does not finish in time: notSaved and free, initiator cancelledByPeer', () async {
      final (a, b) = await twoStacks(saveTimeoutB: Duration.zero);
      await begin(a, b);
      b.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      a.coordinator.answerAsInitiator(matches: true);
      await outcomeOf(b, PairingOutcome.notSaved);
      expect(b.coordinator.busy, isFalse);
      await outcomeOf(a, PairingOutcome.cancelledByPeer);
      expect(a.paired.devices, isEmpty);
    });
  });

  group('the initiator only saves after its own confirmation (RF-88)', () {
    test('a receiver that says paired before the user confirmed: cancel and failed', () async {
      final a = await stackA();
      final fake = await fakeB();
      fake.handlers[ApiPaths.pairWait] = (_) => FakeAnswer.state('paired');
      a.coordinator.tryPair(fakeTarget(a, fake));
      await outcomeOf(a, PairingOutcome.failed);
      await waitUntil(() => fake.count(ApiPaths.pairCancel) == 1);
      await pause();
      expect(fake.count(ApiPaths.pairCancel), 1);
      expect(fake.count(ApiPaths.pairConfirm), 0);
      expect(a.paired.devices, isEmpty);
      expect(a.completions, isEmpty);
    });
  });
}
