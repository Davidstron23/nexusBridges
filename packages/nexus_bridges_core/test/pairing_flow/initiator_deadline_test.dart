import 'dart:async';

import 'package:nexus_bridges_core/src/pairing_flow/crypto.dart';
import 'package:nexus_bridges_core/src/pairing_flow/pairing_flow.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/server/server.dart';
import 'package:test/test.dart';

import '../server/api_server_harness.dart';
import 'initiator_harness.dart';
import 'initiator_support.dart';

void main() {
  setUpAll(prepareInitiatorIdentities);

  group('hard deadline and pace of the waits (Q-2, V2, RF-90)', () {
    test(
      'a receiver that says pending forever: still waiting at 69.999 s, '
      'expired at 70 s with one cancel, and then nothing more is sent',
      () async {
        final a = await stackA();
        final fake = await fakeB();
        fake.handlers[ApiPaths.pairConfirm] = (_) =>
            const FakeAnswer(503, {'error': 'unavailable'});
        fake.handlers[ApiPaths.pairWait] = (_) => FakeAnswer.state('pending');
        await fakeComparing(a, fake);
        a.coordinator.answerAsInitiator(matches: true);
        expect(a.view!.phase, PairingPhase.waitingPeer);
        await waitUntil(() => fake.count(ApiPaths.pairConfirm) >= 1);

        a.clock.advance(const Duration(seconds: 69, milliseconds: 999));
        await pause();
        expect(a.view!.phase, PairingPhase.waitingPeer);
        expect(a.coordinator.busy, isTrue);
        expect(fake.count(ApiPaths.pairCancel), 0);

        a.clock.advance(const Duration(milliseconds: 1));
        await outcomeOf(a, PairingOutcome.expired);
        expect(a.coordinator.busy, isFalse);
        await waitUntil(() => fake.count(ApiPaths.pairCancel) == 1);
        final cancel = fake.callsTo(ApiPaths.pairCancel).single.body;
        expect(cancel['reason'], 'expired');
        expect(cancel['session'], toHex(fake.session));
        final confirms = fake.count(ApiPaths.pairConfirm);
        final waits = fake.count(ApiPaths.pairWait);
        await pause(const Duration(milliseconds: 1500));
        expect(fake.count(ApiPaths.pairConfirm), confirms);
        expect(fake.count(ApiPaths.pairWait), waits);
        expect(fake.count(ApiPaths.pairCancel), 1);
        expect(a.paired.devices, isEmpty);
        expect(a.events, isEmpty);
      },
    );

    test('once expired the device is free again: another one can pair with '
        'it as receiver', () async {
      final a = await stackA();
      final fake = await fakeB();
      fake.handlers[ApiPaths.pairConfirm] = (_) =>
          const FakeAnswer(503, {'error': 'unavailable'});
      fake.handlers[ApiPaths.pairWait] = (_) => FakeAnswer.state('pending');
      await fakeComparing(a, fake);
      a.coordinator.answerAsInitiator(matches: true);
      a.clock.advance(const Duration(seconds: 70));
      await outcomeOf(a, PairingOutcome.expired);
      final c = await stackC();

      expect(c.coordinator.tryPair(c.targetOf(a)), PairStart.started);

      await waitUntil(
        () =>
            c.view?.phase == PairingPhase.comparing &&
            a.view?.role == PairingRole.receiver &&
            a.view?.phase == PairingPhase.comparing,
        reason: 'C and A comparing',
      );
      c.coordinator.cancelAsInitiator();
    });

    test('control: in comparing the deadline is still 60 s', () async {
      final a = await stackA();
      final fake = await fakeB();
      await fakeComparing(a, fake);
      a.clock.advance(const Duration(seconds: 59, milliseconds: 999));
      await pause();
      expect(a.view!.phase, PairingPhase.comparing);
      a.clock.advance(const Duration(milliseconds: 1));
      await outcomeOf(a, PairingOutcome.expired);
    });

    test('a pending that comes back at once is followed by the next wait only '
        'after the retry interval', () async {
      const retry = Duration(milliseconds: 400);
      final a = await PairingStack.start(
        identity: ia,
        address: loopback,
        name: 'Stack A',
        confirmRetry: retry,
      );
      final fake = await fakeB();
      fake.handlers[ApiPaths.pairWait] = (_) => FakeAnswer.state('pending');
      await fakeComparing(a, fake);

      await waitUntil(
        () => fake.count(ApiPaths.pairWait) >= 4,
        reason: 'four waits',
      );

      final waits = fake.callsTo(ApiPaths.pairWait);
      for (var i = 1; i < waits.length; i++) {
        expect(
          waits[i].at.difference(waits[i - 1].at),
          greaterThanOrEqualTo(retry - const Duration(milliseconds: 30)),
          reason: 'gap before wait ${i + 1}',
        );
      }
      expect(a.view!.phase, PairingPhase.comparing);
    });

    test('the pause is measured with the injected clock: a pending that took '
        'the whole interval is followed by the next wait at once', () async {
      const retry = Duration(seconds: 5);
      final a = await PairingStack.start(
        identity: ia,
        address: loopback,
        name: 'Stack A',
        confirmRetry: retry,
      );
      final fake = await fakeB();
      fake.handlers[ApiPaths.pairWait] = (_) {
        a.clock.advance(retry);
        return FakeAnswer.state('pending');
      };
      await fakeComparing(a, fake);

      await waitUntil(
        () => fake.count(ApiPaths.pairWait) >= 3,
        reason: 'three waits',
      );

      final waits = fake.callsTo(ApiPaths.pairWait);
      for (var i = 1; i < 3; i++) {
        expect(
          waits[i].at.difference(waits[i - 1].at),
          lessThan(const Duration(seconds: 4)),
        );
      }
    });

    test('control: with a clock that does not move, the same interval holds '
        'the second wait back', () async {
      const retry = Duration(seconds: 5);
      final a = await PairingStack.start(
        identity: ia,
        address: loopback,
        name: 'Stack A',
        confirmRetry: retry,
      );
      final fake = await fakeB();
      fake.handlers[ApiPaths.pairWait] = (_) => FakeAnswer.state('pending');
      await fakeComparing(a, fake);
      await waitUntil(() => fake.count(ApiPaths.pairWait) >= 1);

      await pause(const Duration(seconds: 1));

      expect(fake.count(ApiPaths.pairWait), 1);
    });
  });

  group('the initiator tells the receiver when it gives up (Q-3)', () {
    for (final trigger in ['networkChanged', 'lost']) {
      test('after "matches", $trigger sends one cancel and the receiver does '
          'not save even if its user confirms later', () async {
        final (a, b) = await twoStacks();
        await begin(a, b);
        a.coordinator.answerAsInitiator(matches: true);
        await waitUntil(
          () => b.handledOn(ApiPaths.pairConfirm) >= 1,
          reason: 'confirm reached B',
        );
        if (trigger == 'networkChanged') {
          a.coordinator.interfacesChanged(const {});
          expect(a.view!.outcome, PairingOutcome.networkChanged);
        } else {
          b.wrappers[ApiPaths.pairWait] = (call, inner) async =>
              const ApiReply(200, {'state': 'maybe'});
          await outcomeOf(a, PairingOutcome.lost);
        }
        expect(a.coordinator.busy, isFalse);

        await waitUntil(
          () => b.handledOn(ApiPaths.pairCancel) == 1,
          reason: 'cancel reached B',
        );
        await outcomeOf(b, PairingOutcome.cancelledByPeer);
        b.coordinator.answerAsReceiver(ReceiverAnswer.matches);
        await pause();

        expect(b.view!.outcome, PairingOutcome.cancelledByPeer);
        expect(b.paired.isPaired(a.fingerprint), isFalse);
        expect(a.paired.isPaired(b.fingerprint), isFalse);
        expect(await b.reloadPaired(), isEmpty);
        expect(b.completions, isEmpty);
        expect(a.completions, isEmpty);
        expect(b.handledOn(ApiPaths.pairCancel), 1);
      });
    }

    test('the view changes at once and the cancel gives up after about '
        '1 s when the receiver keeps it hanging', () async {
      final a = await stackA();
      final fake = await fakeB();
      fake.handlers[ApiPaths.pairWait] = (_) => const FakeAnswer.drop();
      fake.handlers[ApiPaths.pairCancel] = (_) => const FakeAnswer.hold();
      expect(a.coordinator.tryPair(fakeTarget(a, fake)), PairStart.started);
      await outcomeOf(a, PairingOutcome.lost);
      expect(a.coordinator.busy, isFalse);

      await waitUntil(() => fake.heldOpened == 1, reason: 'cancel held');
      expect(a.view!.outcome, PairingOutcome.lost);
      await waitUntil(
        () => fake.heldClosed == 1,
        limit: const Duration(seconds: 6),
        reason: 'cancel given up by the initiator',
      );
      expect(fake.count(ApiPaths.pairCancel), 1);
    });
  });

  group('cancel while pair/start is on its way (Q-6)', () {
    test('the receiver gets the cancel as soon as the start returns and is '
        'free for a third device without waiting for its 10 s', () async {
      final (a, b) = await twoStacks();
      final gate = Completer<void>();
      b.wrappers[ApiPaths.pairStart] = (call, inner) async {
        final reply = await inner(call);
        await gate.future;
        return reply;
      };
      expect(a.coordinator.tryPair(a.targetOf(b)), PairStart.started);
      await waitUntil(() => b.coordinator.busy, reason: 'B reserved');

      a.coordinator.cancelAsInitiator();
      expect(a.view, isNull);
      expect(a.coordinator.busy, isFalse);
      gate.complete();

      await waitUntil(
        () => b.handledOn(ApiPaths.pairCancel) == 1,
        reason: 'cancel reached B',
      );
      await waitUntil(() => !b.coordinator.busy, reason: 'B free');
      expect(b.view, isNull);
      expect(b.handledOn(ApiPaths.pairReveal), 0);
      expect(
        b.calls[ApiPaths.pairCancel]!.single.json,
        containsPair('reason', 'cancelled'),
      );
      final c = await stackC();
      expect(c.coordinator.tryPair(c.targetOf(b)), PairStart.started);
      await waitUntil(
        () =>
            c.view?.phase == PairingPhase.comparing &&
            b.view?.phase == PairingPhase.comparing,
        reason: 'C and B comparing',
      );
      expect(b.view!.peerFingerprint, c.fingerprint);
      c.coordinator.cancelAsInitiator();
    });

    test('a start that comes back without a session after the cancel sends '
        'nothing more', () async {
      final a = await stackA();
      final fake = await fakeB();
      final gate = Completer<void>();
      fake.handlers[ApiPaths.pairStart] = (_) async {
        await gate.future;
        return const FakeAnswer(409, {'error': 'busy'});
      };
      a.coordinator.tryPair(fakeTarget(a, fake));
      await waitUntil(() => fake.count(ApiPaths.pairStart) == 1);
      a.coordinator.cancelAsInitiator();
      gate.complete();
      await pause(const Duration(milliseconds: 500));
      expect(fake.calls.map((c) => c.path), [ApiPaths.pairStart]);
      expect(a.view, isNull);
    });

    test('the expiry while the start is on its way also sends the deferred '
        'cancel, with reason expired', () async {
      final a = await stackA();
      final fake = await fakeB();
      final gate = Completer<void>();
      fake.handlers[ApiPaths.pairStart] = (_) async {
        await gate.future;
        return FakeAnswer(200, {
          'session': toHex(fake.session),
          'commitment': toHex(fake.cr),
        });
      };
      a.coordinator.tryPair(fakeTarget(a, fake));
      await waitUntil(() => fake.count(ApiPaths.pairStart) == 1);
      a.clock.advance(const Duration(seconds: 60));
      await outcomeOf(a, PairingOutcome.expired);
      gate.complete();
      await waitUntil(() => fake.count(ApiPaths.pairCancel) == 1);
      final cancel = fake.callsTo(ApiPaths.pairCancel).single.body;
      expect(cancel['reason'], 'expired');
      expect(cancel['session'], toHex(fake.session));
      expect(fake.count(ApiPaths.pairReveal), 0);
    });

    test('close with the start still on its way aborts it and sends no '
        'cancel', () async {
      final a = await stackA();
      final fake = await fakeB();
      fake.handlers[ApiPaths.pairStart] = (_) => const FakeAnswer.hold();
      a.coordinator.tryPair(fakeTarget(a, fake));
      await waitUntil(() => fake.heldOpened == 1, reason: 'start held');
      a.coordinator.cancelAsInitiator();
      await pause();
      expect(fake.heldClosed, 0);

      await a.coordinator.close().timeout(const Duration(seconds: 5));

      await waitUntil(
        () => fake.heldClosed == 1,
        limit: const Duration(seconds: 5),
        reason: 'start aborted by close',
      );
      await pause();
      expect(fake.count(ApiPaths.pairCancel), 0);
      expect(fake.count(ApiPaths.pairReveal), 0);
    });
  });

  group('only on request (RF-69)', () {
    test('ticks and network changes never send a start', () async {
      final (a, b) = await twoStacks();
      a.coordinator.interfacesChanged({a.iface.id});
      a.coordinator.interfacesChanged(const {});
      a.clock.advance(const Duration(minutes: 5));
      await pause(const Duration(milliseconds: 500));
      expect(b.handledTotal, 0);
      expect(a.view, isNull);
    });
  });
}
