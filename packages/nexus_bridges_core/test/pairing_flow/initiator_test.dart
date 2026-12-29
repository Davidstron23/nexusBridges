import 'dart:async';
import 'dart:io';

import 'package:nexus_bridges_core/src/pairing/pairing.dart';
import 'package:nexus_bridges_core/src/pairing_flow/crypto.dart';
import 'package:nexus_bridges_core/src/pairing_flow/pairing_flow.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:test/test.dart';

import 'initiator_harness.dart';
import 'receiver_harness.dart' show lockFile, showsNewPairing;
import 'initiator_support.dart';

void main() {
  setUpAll(prepareInitiatorIdentities);

  group('full pairing between two stacks (C45, C52, RF-72, RF-73, RF-87, RF-88, RF-97)', () {
    test('connecting at once, then the same code on both sides', () async {
      final (a, b) = await twoStacks();
      expect(a.coordinator.tryPair(a.targetOf(b)), PairStart.started);
      expect(
        a.view,
        PairingView(
          role: PairingRole.initiator,
          phase: PairingPhase.connecting,
          peerFingerprint: b.fingerprint,
          peerName: 'Stack B',
        ),
      );
      expect(a.coordinator.busy, isTrue);
      await bothComparing(a, b);
      final code = a.view!.code;
      expect(code, matches(RegExp(r'^[0-9]{6}$')));
      expect(b.view!.code, code);
      expect(a.view!.role, PairingRole.initiator);
      expect(a.view!.peerFingerprint, b.fingerprint);
      expect(a.view!.peerName, 'Stack B');
      expect(a.view!.outcome, isNull);
      expect(b.view!.role, PairingRole.receiver);
      expect(b.view!.peerFingerprint, a.fingerprint);
      expect(b.view!.peerName, 'Stack A');
    });

    test('a target name with control characters is shown sanitized', () async {
      final (a, b) = await twoStacks();
      const raw = 'Stack\u202EB';
      a.coordinator.tryPair(a.targetOf(b, name: raw));
      expect(a.view!.peerName, sanitizeDisplayName(raw));
      expect(a.view!.peerName, isNot(contains('\u202E')));
      await bothComparing(a, b);
      expect(a.view!.peerName, sanitizeDisplayName(raw));
    });

    test(
      'receiver confirms first: nothing is saved until the initiator confirms',
      () async {
        final (a, b) = await twoStacks();
        await begin(a, b);
        b.coordinator.answerAsReceiver(ReceiverAnswer.matches);
        await waitUntil(() => b.view?.phase == PairingPhase.waitingPeer);
        await pause(const Duration(milliseconds: 500));
        expect(b.paired.isPaired(a.fingerprint), isFalse);
        expect(a.paired.isPaired(b.fingerprint), isFalse);
        expect(a.view!.phase, PairingPhase.comparing);
        a.coordinator.answerAsInitiator(matches: true);
        await waitUntil(
          () =>
              a.paired.isPaired(b.fingerprint) &&
              b.paired.isPaired(a.fingerprint) &&
              showsNewPairing(a.view, peer: b.fingerprint) &&
              showsNewPairing(b.view, peer: a.fingerprint),
          reason: 'both paired',
        );
        expect(a.coordinator.busy, isFalse);
        expect(b.coordinator.busy, isFalse);
      },
    );

    test(
      'initiator confirms first: nothing is saved until the receiver confirms',
      () async {
        final (a, b) = await twoStacks();
        await begin(a, b);
        final code = a.view!.code;
        a.coordinator.answerAsInitiator(matches: true);
        expect(a.view!.phase, PairingPhase.waitingPeer);
        expect(a.view!.code, code);
        await waitUntil(() => b.handledOn(ApiPaths.pairConfirm) >= 1);
        await pause(const Duration(milliseconds: 500));
        expect(a.paired.isPaired(b.fingerprint), isFalse);
        expect(b.paired.isPaired(a.fingerprint), isFalse);
        expect(b.view!.phase, PairingPhase.comparing);
        expect(a.view!.phase, PairingPhase.waitingPeer);
        b.coordinator.answerAsReceiver(ReceiverAnswer.matches);
        await waitUntil(
          () =>
              a.paired.isPaired(b.fingerprint) &&
              b.paired.isPaired(a.fingerprint) &&
              showsNewPairing(a.view, peer: b.fingerprint) &&
              showsNewPairing(b.view, peer: a.fingerprint),
          reason: 'both paired',
        );
      },
    );

    test(
      'a new pairing is stored as foreign on both sides, on disk, with isNew',
      () async {
        final (a, b) = await twoStacks();
        await begin(a, b);
        b.coordinator.answerAsReceiver(ReceiverAnswer.matches);
        a.coordinator.answerAsInitiator(matches: true);
        await waitUntil(
          () => a.completions.isNotEmpty && b.completions.isNotEmpty,
          reason: 'completions',
        );
        final onA = a.paired.deviceOf(b.fingerprint)!;
        expect(onA.relation, PeerRelation.foreign);
        expect(onA.name, 'Stack B');
        expect(onA.certificatePem, ib.certificate.pem);
        final onB = b.paired.deviceOf(a.fingerprint)!;
        expect(onB.relation, PeerRelation.foreign);
        expect(onB.name, 'Stack A');
        expect(a.completions.single.fingerprint, b.fingerprint);
        expect(a.completions.single.name, 'Stack B');
        expect(a.completions.single.isNew, isTrue);
        expect(b.completions.single.fingerprint, a.fingerprint);
        expect(b.completions.single.isNew, isTrue);
        final stored = await a.reloadPaired();
        expect(stored.map((d) => d.fingerprint), [b.fingerprint]);
        expect(stored.single.relation, PeerRelation.foreign);
        await waitUntil(
          () => showsNewPairing(b.view, peer: a.fingerprint),
          reason: 'B shows the new pairing',
        );
        expect(
          a.views.last,
          PairingView(
            role: PairingRole.initiator,
            phase: PairingPhase.finished,
            peerFingerprint: b.fingerprint,
            peerName: 'Stack B',
            outcome: PairingOutcome.paired,
            isNew: true,
          ),
        );
        expect(b.view!.role, PairingRole.receiver);
        expect(b.view!.peerName, 'Stack A');
        a.coordinator.dismissOutcome();
        b.coordinator.dismissOutcome();
        expect(a.view, isNull);
        expect(b.view, isNull);
      },
    );

    test('pairing again with an already paired device keeps it (isNew: false, RF-85)', () async {
      final (a, b) = await twoStacks();
      await a.pairWith([ib]);
      await b.pairWith([ia]);
      await begin(a, b);
      expect(b.view!.alreadyPaired, isTrue);
      b.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      a.coordinator.answerAsInitiator(matches: true);
      await outcomeOf(a, PairingOutcome.paired);
      expect(a.view!.phase, PairingPhase.finished);
      expect(a.coordinator.busy, isFalse);
      expect(a.completions.single.isNew, isFalse);
      expect(a.completions.single.fingerprint, b.fingerprint);
      expect(a.paired.deviceOf(b.fingerprint)!.relation, PeerRelation.mine);
      expect(a.paired.devices, hasLength(1));
      await waitUntil(() => b.completions.isNotEmpty);
      expect(b.completions.single.isNew, isFalse);
      expect(b.paired.deviceOf(a.fingerprint)!.relation, PeerRelation.mine);
      a.coordinator.dismissOutcome();
      expect(a.view, isNull);
    });
  });

  group('mismatch and cancel (C46, RF-89, RF-108)', () {
    test('initiator says it does not match: its view closes, the receiver sees cancelledByPeer', () async {
      final (a, b) = await twoStacks();
      await begin(a, b);
      a.coordinator.answerAsInitiator(matches: false);
      expect(a.view, isNull);
      expect(a.coordinator.busy, isFalse);
      await outcomeOf(b, PairingOutcome.cancelledByPeer);
      expect(b.handledOn(ApiPaths.pairCancel), 1);
      expect(
        b.calls[ApiPaths.pairCancel]!.single.json,
        containsPair('reason', 'cancelled'),
      );
      expect(a.paired.devices, isEmpty);
      expect(b.paired.devices, isEmpty);
      expect(a.events, isEmpty);
    });

    test('initiator cancels while comparing: same as no match', () async {
      final (a, b) = await twoStacks();
      await begin(a, b);
      a.coordinator.cancelAsInitiator();
      expect(a.view, isNull);
      expect(a.coordinator.busy, isFalse);
      await outcomeOf(b, PairingOutcome.cancelledByPeer);
      await pause();
      expect(b.handledOn(ApiPaths.pairCancel), 1);
      expect(a.paired.devices, isEmpty);
      expect(b.paired.devices, isEmpty);
    });

    test(
      'initiator cancels while connecting: no session, no cancel, no reveal',
      () async {
        final a = await stackA();
        final fake = await fakeB();
        fake.handlers[ApiPaths.pairStart] = (_) => fake.hang();
        a.coordinator.tryPair(fakeTarget(a, fake));
        await waitUntil(() => fake.count(ApiPaths.pairStart) == 1);
        a.coordinator.cancelAsInitiator();
        expect(a.view, isNull);
        expect(a.coordinator.busy, isFalse);
        await pause();
        expect(fake.count(ApiPaths.pairCancel), 0);
        expect(fake.count(ApiPaths.pairReveal), 0);
      },
    );

    test('cancel in the same turn as tryPair: closed view at once, and the '
        'start already on its way is followed by one cancel with its session '
        'and nothing else (Q-6)', () async {
      final a = await stackA();
      final fake = await fakeB();
      expect(a.coordinator.tryPair(fakeTarget(a, fake)), PairStart.started);
      a.coordinator.cancelAsInitiator();
      expect(a.view, isNull);
      expect(a.coordinator.busy, isFalse);
      await waitUntil(() => fake.count(ApiPaths.pairCancel) == 1);
      await pause();
      expect(fake.calls.map((c) => c.path), [
        ApiPaths.pairStart,
        ApiPaths.pairCancel,
      ]);
      final cancel = fake.callsTo(ApiPaths.pairCancel).single.body;
      expect(cancel['session'], toHex(fake.session));
      expect(cancel['reason'], 'cancelled');
      expect(a.view, isNull);
      expect(a.events, isEmpty);
    });

    test(
      'receiver says it does not match: initiator ends in cancelledByPeer',
      () async {
        final (a, b) = await twoStacks();
        await begin(a, b);
        b.coordinator.answerAsReceiver(ReceiverAnswer.mismatch);
        await outcomeOf(a, PairingOutcome.cancelledByPeer);
        expect(a.view!.phase, PairingPhase.finished);
        expect(a.coordinator.busy, isFalse);
        expect(a.paired.devices, isEmpty);
        expect(b.paired.devices, isEmpty);
      },
    );

    test('receiver ignores: initiator cancelledByPeer and a new attempt is rejected', () async {
      final (a, b) = await twoStacks();
      await begin(a, b);
      b.coordinator.answerAsReceiver(ReceiverAnswer.ignore);
      await outcomeOf(a, PairingOutcome.cancelledByPeer);
      await waitUntil(() => b.ignored.isIgnored(a.fingerprint));
      a.coordinator.dismissOutcome();
      expect(a.view, isNull);
      expect(a.coordinator.tryPair(a.targetOf(b)), PairStart.started);
      await outcomeOf(a, PairingOutcome.rejected);
      expect(a.paired.devices, isEmpty);
      expect(b.paired.devices, isEmpty);
    });

    test('E276 RF-248 RF-89: after "matches" the initiator cancels while '
        'waiting: its view closes, the receiver gets one cancel, counts it '
        'and nothing is saved on either side', () async {
      final (a, b) = await twoStacks();
      await begin(a, b);
      a.coordinator.answerAsInitiator(matches: true);
      expect(a.view!.phase, PairingPhase.waitingPeer);
      await waitUntil(
        () => b.handledOn(ApiPaths.pairConfirm) >= 1,
        reason: 'confirm reached B',
      );

      a.coordinator.cancelAsInitiator();

      expect(a.view, isNull);
      expect(a.coordinator.busy, isFalse);
      await outcomeOf(b, PairingOutcome.cancelledByPeer);
      final confirms = b.handledOn(ApiPaths.pairConfirm);
      final waits = b.handledOn(ApiPaths.pairWait);
      expect(b.view!.phase, PairingPhase.finished);
      expect(b.view!.peerFingerprint, a.fingerprint);
      await waitUntil(() => b.events.isNotEmpty, reason: 'event on B');
      expect(
        b.events.single,
        isA<PairingAttemptRejected>()
            .having((e) => e.fingerprint, 'fingerprint', a.fingerprint)
            .having((e) => e.cause, 'cause', AttemptCause.cancelledAfterReveal),
      );

      await pause(const Duration(milliseconds: 1500));
      expect(b.handledOn(ApiPaths.pairCancel), 1);
      expect(
        b.calls[ApiPaths.pairCancel]!.single.json,
        containsPair('reason', 'cancelled'),
      );
      expect(b.handledOn(ApiPaths.pairConfirm), confirms);
      expect(b.handledOn(ApiPaths.pairWait), waits);
      expect(a.view, isNull);
      expect(a.events, isEmpty);
      expect(b.completions, isEmpty);
      expect(a.paired.devices, isEmpty);
      expect(b.paired.devices, isEmpty);
      expect(await a.reloadPaired(), isEmpty);
      expect(await b.reloadPaired(), isEmpty);
    });

    test('E276: once cancelled while waiting, a late "matches" of the '
        'receiver user saves nothing', () async {
      final (a, b) = await twoStacks();
      await begin(a, b);
      a.coordinator.answerAsInitiator(matches: true);
      await waitUntil(() => b.handledOn(ApiPaths.pairConfirm) >= 1);
      a.coordinator.cancelAsInitiator();
      await outcomeOf(b, PairingOutcome.cancelledByPeer);

      b.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      await pause();

      expect(b.view!.outcome, PairingOutcome.cancelledByPeer);
      expect(a.paired.devices, isEmpty);
      expect(b.paired.devices, isEmpty);
      expect(a.completions, isEmpty);
      expect(b.completions, isEmpty);
    });

    test('E276: "does not match" while waiting does nothing; the receiver '
        'gets no cancel and its "matches" pairs both', () async {
      final (a, b) = await twoStacks();
      await begin(a, b);
      a.coordinator.answerAsInitiator(matches: true);
      final waiting = a.view;
      expect(waiting!.phase, PairingPhase.waitingPeer);

      a.coordinator.answerAsInitiator(matches: false);
      a.coordinator.answerAsInitiator(matches: true);

      expect(a.view, waiting);
      expect(a.coordinator.busy, isTrue);
      await pause();
      expect(a.view, waiting);
      expect(b.handledOn(ApiPaths.pairCancel), 0);
      expect(b.view!.phase, PairingPhase.comparing);
      b.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      await waitUntil(
        () =>
            a.paired.isPaired(b.fingerprint) &&
            b.paired.isPaired(a.fingerprint),
        reason: 'both paired',
      );
      expect(b.handledOn(ApiPaths.pairCancel), 0);
      expect(b.events.whereType<PairingAttemptRejected>(), isEmpty);
    });

    test(
      'E276: cancelling twice while waiting sends a single cancel',
      () async {
        final (a, b) = await twoStacks();
        await begin(a, b);
        a.coordinator.answerAsInitiator(matches: true);
        await waitUntil(() => b.handledOn(ApiPaths.pairConfirm) >= 1);

        a.coordinator.cancelAsInitiator();
        a.coordinator.cancelAsInitiator();

        expect(a.view, isNull);
        await outcomeOf(b, PairingOutcome.cancelledByPeer);
        a.coordinator.cancelAsInitiator();
        await pause(const Duration(milliseconds: 600));
        expect(b.handledOn(ApiPaths.pairCancel), 1);
        expect(b.events.whereType<PairingAttemptRejected>(), hasLength(1));
      },
    );

    test('E276 R78 [SEG]: a pair/confirm already on its way that comes back '
        '"paired" after the cancel saves nothing and completes '
        'nothing', () async {
      final a = await stackA();
      final fake = await fakeB();
      final gate = Completer<void>();
      addTearDown(() {
        if (!gate.isCompleted) gate.complete();
      });
      fake.handlers[ApiPaths.pairConfirm] = (_) async {
        await gate.future;
        return FakeAnswer.state('paired');
      };
      await fakeComparing(a, fake);
      a.coordinator.answerAsInitiator(matches: true);
      expect(a.view!.phase, PairingPhase.waitingPeer);
      await waitUntil(
        () => fake.count(ApiPaths.pairConfirm) >= 1,
        reason: 'confirm held in B',
      );

      a.coordinator.cancelAsInitiator();
      expect(a.view, isNull);
      gate.complete();

      await waitUntil(
        () => fake.count(ApiPaths.pairCancel) == 1,
        reason: 'cancel reached B',
      );
      await pause(const Duration(milliseconds: 1000));
      expect(fake.count(ApiPaths.pairCancel), 1);
      final cancel = fake.callsTo(ApiPaths.pairCancel).single.body;
      expect(cancel['session'], toHex(fake.session));
      expect(cancel['reason'], 'cancelled');
      expect(a.view, isNull);
      expect(a.coordinator.busy, isFalse);
      expect(a.paired.devices, isEmpty);
      expect(a.events.whereType<PairingCompleted>(), isEmpty);
      expect(a.events, isEmpty);
      expect(await a.reloadPaired(), isEmpty);
    });

    test('E276 [SEG]: cancelling while the initiator is already saving does '
        'nothing and the pairing completes', () async {
      final a = await stackA();
      final fake = await fakeB();
      fake.handlers[ApiPaths.pairConfirm] = (_) => FakeAnswer.state('paired');
      a.storeDir.createSync(recursive: true);
      final lock = lockFile(a.pairedFile);
      await fakeComparing(a, fake);
      a.coordinator.answerAsInitiator(matches: true);
      await waitUntil(
        () => fake.count(ApiPaths.pairConfirm) >= 1,
        reason: 'confirm answered paired',
      );
      await waitUntil(() => a.storeHasTemporaryFile, reason: 'saving held');
      expect(a.view?.phase, PairingPhase.waitingPeer, reason: 'still saving');

      a.coordinator.cancelAsInitiator();
      a.coordinator.answerAsInitiator(matches: false);

      expect(a.view?.phase, PairingPhase.waitingPeer);
      lock.release();
      await waitUntil(() => a.completions.isNotEmpty, reason: 'completed');
      expect(showsNewPairing(a.view, peer: fake.fingerprint), isTrue);
      expect(a.paired.isPaired(fake.fingerprint), isTrue);
      expect(await a.reloadPaired(), hasLength(1));
      expect(a.completions.single.fingerprint, fake.fingerprint);
      await pause();
      expect(fake.count(ApiPaths.pairCancel), 0);
    });

    test('answers without a pairing in course do nothing', () async {
      final a = await stackA();
      a.coordinator.answerAsInitiator(matches: true);
      a.coordinator.answerAsInitiator(matches: false);
      a.coordinator.cancelAsInitiator();
      expect(a.view, isNull);
      expect(a.coordinator.busy, isFalse);
      expect(a.views, isEmpty);
    });
  });

  group('expiry (C47, C100, RF-90)', () {
    test('shared clock, nobody confirmed: both end in expired', () async {
      final clock = StackClock();
      final (a, b) = await twoStacks(clockA: clock, clockB: clock);
      await begin(a, b);
      clock.advance(const Duration(seconds: 61));
      await outcomeOf(a, PairingOutcome.expired);
      await outcomeOf(b, PairingOutcome.expired);
      expect(a.paired.devices, isEmpty);
      expect(b.paired.devices, isEmpty);
      expect(a.coordinator.busy, isFalse);
      expect(b.coordinator.busy, isFalse);
    });

    test(
      'shared clock, only the initiator confirmed: both end in expired',
      () async {
        final clock = StackClock();
        final (a, b) = await twoStacks(clockA: clock, clockB: clock);
        await begin(a, b);
        a.coordinator.answerAsInitiator(matches: true);
        await waitUntil(() => b.handledOn(ApiPaths.pairConfirm) >= 1);
        clock.advance(const Duration(seconds: 61));
        await outcomeOf(a, PairingOutcome.expired);
        await outcomeOf(b, PairingOutcome.expired);
        expect(a.paired.devices, isEmpty);
        expect(b.paired.devices, isEmpty);
      },
    );

    test('only the initiator clock reaches 60 s: the receiver, 55 s into the '
        'session, gets cancel with reason expired and ends in expired without '
        'counting it', () async {
      final (a, b) = await twoStacks(
        clockA: StackClock(),
        clockB: StackClock(),
        pollHoldB: const Duration(seconds: 6),
      );
      await begin(a, b);
      await waitUntil(() => b.handledOn(ApiPaths.pairWait) >= 1);
      await pause();
      b.clock.advance(const Duration(seconds: 55));
      a.clock.advance(const Duration(seconds: 61));
      await outcomeOf(a, PairingOutcome.expired);
      await outcomeOf(b, PairingOutcome.expired);
      expect(b.handledOn(ApiPaths.pairCancel), 1);
      expect(
        b.calls[ApiPaths.pairCancel]!.single.json,
        containsPair('reason', 'expired'),
      );
      expect(b.paired.devices, isEmpty);
      expect(b.events.whereType<PairingAttemptRejected>(), isEmpty);
    });

    test('an initiator whose clock reaches 60 s while the receiver is only '
        'a few seconds in: the receiver counts it as a cancel after the '
        'reveal (N1)', () async {
      final (a, b) = await twoStacks(
        clockA: StackClock(),
        clockB: StackClock(),
      );
      await begin(a, b);
      a.clock.advance(const Duration(seconds: 61));
      await outcomeOf(a, PairingOutcome.expired);
      await outcomeOf(b, PairingOutcome.cancelledByPeer);
      expect(
        b.calls[ApiPaths.pairCancel]!.single.json,
        containsPair('reason', 'expired'),
      );
      await waitUntil(() => b.events.isNotEmpty);
      expect(
        b.events.whereType<PairingAttemptRejected>().single.cause,
        AttemptCause.cancelledAfterReveal,
      );
    });

    test('59 s are not enough to expire', () async {
      final (a, b) = await twoStacks(
        clockA: StackClock(),
        clockB: StackClock(),
      );
      await begin(a, b);
      a.clock.advance(const Duration(seconds: 59));
      await pause();
      expect(a.view!.phase, PairingPhase.comparing);
      expect(b.handledOn(ApiPaths.pairCancel), 0);
    });

    test(
      'cancel goes out on its own signal while a held wait is in flight (C100)',
      () async {
        final (a, b) = await twoStacks(pollHoldB: const Duration(seconds: 6));
        await begin(a, b);
        await waitUntil(() => b.handledOn(ApiPaths.pairWait) >= 1);
        await pause();
        final stopwatch = Stopwatch()..start();
        a.coordinator.cancelAsInitiator();
        await outcomeOf(b, PairingOutcome.cancelledByPeer);
        expect(stopwatch.elapsed, lessThan(const Duration(seconds: 3)));
        expect(b.handledOn(ApiPaths.pairCancel), 1);
      },
    );

    test('expiry while connecting sends no cancel (no session yet)', () async {
      final a = await stackA();
      final fake = await fakeB();
      fake.handlers[ApiPaths.pairStart] = (_) => fake.hang();
      a.coordinator.tryPair(fakeTarget(a, fake));
      await waitUntil(() => fake.count(ApiPaths.pairStart) == 1);
      a.clock.advance(const Duration(seconds: 60));
      await outcomeOf(a, PairingOutcome.expired);
      await pause();
      expect(fake.count(ApiPaths.pairCancel), 0);
    });

    test(
      'expiry while comparing sends one cancel with reason expired',
      () async {
        final a = await stackA();
        final fake = await fakeB();
        await fakeComparing(a, fake);
        a.clock.advance(const Duration(seconds: 60));
        await outcomeOf(a, PairingOutcome.expired);
        await waitUntil(() => fake.count(ApiPaths.pairCancel) == 1);
        await pause();
        expect(fake.count(ApiPaths.pairCancel), 1);
        expect(
          fake.callsTo(ApiPaths.pairCancel).single.body['reason'],
          'expired',
        );
        expect(
          fake.callsTo(ApiPaths.pairCancel).single.body['session'],
          isA<String>(),
        );
      },
    );
  });

  test('stacks really use 127.0.0.1 and 127.0.0.2', () async {
    final (a, b) = await twoStacks();
    expect(a.address, InternetAddress.loopbackIPv4);
    expect(b.address.address, '127.0.0.2');
  });
}
