import 'dart:async';

import 'package:nexus_bridges_core/src/identity/identity.dart';
import 'package:nexus_bridges_core/src/pairing/pairing.dart';
import 'package:nexus_bridges_core/src/pairing_flow/messages.dart';
import 'package:nexus_bridges_core/src/pairing_flow/pairing_flow.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/storage/storage.dart';
import 'package:test/test.dart';

import '../server/api_server_harness.dart';
import 'receiver_harness.dart';
import 'receiver_support.dart';

void main() {
  setUpAll(prepareReceiverIdentities);

  group('mismatch, ignore and cancel (RF-89, RF-104, RF-106, RF-108)', () {
    test('"mismatch" cancels without saving, closes the notice with no '
        'message and the initiator sees cancelled', () async {
      final fixture = await receiver();
      final initiator = fixture.initiator(a);
      await initiator.begin();

      fixture.coordinator.answerAsReceiver(ReceiverAnswer.mismatch);

      expect(fixture.view, isNull);
      expect(fixture.coordinator.busy, isFalse);
      expectState(await initiator.wait(), 'cancelled');
      expectState(await initiator.confirm(), 'cancelled');
      expect(fixture.paired.devices, isEmpty);
      expect(fixture.events, isEmpty);
    });

    test('3 "mismatch" in a row block the origin for 10 minutes after the '
        'third, with the generic 403 once the global pause is over', () async {
      final fixture = await receiver();
      final first = fixture.now;
      for (final minute in [0, 5, 10]) {
        fixture.now = first.add(Duration(minutes: minute));
        await finishWithMismatch(fixture, a);
      }

      expectRejected(await fixture.initiator(a).start());
      fixture.now = first.add(const Duration(minutes: 19, seconds: 59));
      expectRejected(await fixture.initiator(a).start());
      fixture.now = first.add(const Duration(minutes: 20));
      expect((await fixture.initiator(a).start())!.status, 200);
    });

    test('3 "mismatch" in the same instant also start the global pause: the '
        'next pair/start gets the paused reply and the receiver announces the '
        'pause once (C110)', () async {
      final fixture = await receiver();
      for (var i = 0; i < 3; i++) {
        await finishWithMismatch(fixture, a);
      }

      expectPaused(await fixture.initiator(a).start());
      await eventually(() => fixture.events.isNotEmpty);
      await settle();
      expect(
        fixture.events.single,
        isA<PairingPaused>().having(
          (e) => e.until,
          'until',
          fixture.now.add(Limits.pairingGlobalWindow),
        ),
      );
      fixture.advance(const Duration(minutes: 10));
      expect((await fixture.initiator(a).start())!.status, 200);
    });

    test('a cancel from the initiator after the reveal counts as a mismatch: '
        'two mismatches and that cancel block the origin (RF-106)', () async {
      final fixture = await receiver();
      final first = fixture.now;
      await finishWithMismatch(fixture, a);
      fixture.now = first.add(const Duration(minutes: 5));
      await finishWithMismatch(fixture, a);
      fixture.now = first.add(const Duration(minutes: 10));
      await finishWithPeerCancel(fixture, a);

      expectRejected(await fixture.initiator(a).start());
      await eventually(() => fixture.events.isNotEmpty);
      await settle();
      expect(
        fixture.events.single,
        isA<PairingAttemptRejected>()
            .having((e) => e.fingerprint, 'fingerprint', a.fingerprint)
            .having((e) => e.cause, 'cause', AttemptCause.cancelledAfterReveal),
      );
    });

    test('C122: cancels before the reveal and genuine expiries (50 s or more '
        'after the presentation) neither count nor reset the streak '
        '(RF-106)', () async {
      final fixture = await receiver(ticking: false);
      final first = fixture.now;
      await finishWithMismatch(fixture, a);
      await finishWithMismatch(fixture, a);
      final early = fixture.initiator(a);
      expect((await early.start())!.status, 200);
      expectState(await early.cancel(CancelReason.cancelled), 'cancelled');
      final expired = fixture.initiator(a);
      await expired.begin();
      fixture.advance(Limits.pairingPeerExpiryAfter);
      expectState(await expired.cancel(CancelReason.expired), 'expired');

      fixture.now = first.add(const Duration(minutes: 6));
      await finishWithMismatch(fixture, a);

      fixture.now = first.add(const Duration(minutes: 11));
      expectRejected(await fixture.initiator(a).start());
      final other = fixture.initiator(b, from: otherLoopback);
      expect((await other.start())!.status, 200);
      expectState(await other.cancel(CancelReason.cancelled), 'cancelled');
      fixture.now = first.add(const Duration(minutes: 16));
      expect((await fixture.initiator(a).start())!.status, 200);
      await settle();
      expect(fixture.events, hasLength(1));
      expect(
        fixture.events.single,
        isA<PairingPaused>().having(
          (e) => e.until,
          'until',
          first.add(Limits.pairingGlobalWindow),
        ),
      );
    });

    test('a completed pairing resets the streak (RF-106)', () async {
      final fixture = await receiver();
      await finishWithMismatch(fixture, b);
      await finishWithMismatch(fixture, b);
      await completePairing(fixture, a);
      fixture.advance(const Duration(minutes: 10));
      await finishWithMismatch(fixture, b);
      await finishWithMismatch(fixture, b);

      expect((await fixture.initiator(b).start())!.status, 200);
    });

    test('"ignore" cancels, closes the notice, persists the fingerprint and '
        'later presentations are rejected like any other', () async {
      final fixture = await receiver();
      final initiator = fixture.initiator(a);
      await initiator.begin(name: 'Laptop');

      fixture.coordinator.answerAsReceiver(ReceiverAnswer.ignore);

      expect(fixture.view, isNull);
      expect(fixture.coordinator.busy, isFalse);
      expect(fixture.ignored.isIgnored(a.fingerprint), isTrue);
      expectState(await initiator.wait(), 'cancelled');
      await eventually(() => fixture.ignoredFile.existsSync());
      final reloaded = IgnoredDevicesStore(
        JsonFileStore(fixture.ignoredFile),
        isPaired: (_) => false,
      );
      await reloaded.load();
      expect(reloaded.isIgnored(a.fingerprint), isTrue);
      expect(reloaded.devices.single.name, 'Laptop');
      fixture.views.clear();

      expectRejected(await fixture.initiator(a, from: otherLoopback).start());
      await settle();
      expect(fixture.view, isNull);
      expect(fixture.views, isEmpty);
      expect(fixture.paired.devices, isEmpty);
      expect(fixture.events, isEmpty);
    });

    test('"ignore" that cannot be saved emits IgnoreNotSaved and still ignores '
        'for the session (RF-121)', () async {
      final fixture = await receiver();
      lockFile(fixture.ignoredFile);
      await fixture.initiator(a).begin(name: 'Laptop');

      fixture.coordinator.answerAsReceiver(ReceiverAnswer.ignore);

      await eventually(
        () => fixture.events.isNotEmpty,
        limit: const Duration(seconds: 10),
      );
      final event = fixture.events.single as IgnoreNotSaved;
      expect(event.fingerprint, a.fingerprint);
      expect(event.name, 'Laptop');
      expect(fixture.ignored.isIgnored(a.fingerprint), isTrue);
      expectRejected(await fixture.initiator(a, from: otherLoopback).start());
    });

    test('pair/cancel with reason cancelled ends in cancelledByPeer and the '
        'message stays until it is dismissed', () async {
      final fixture = await receiver();
      final initiator = fixture.initiator(a);
      await initiator.begin(name: 'Laptop');

      expectState(await initiator.cancel(CancelReason.cancelled), 'cancelled');

      expect(fixture.view!.phase, PairingPhase.finished);
      expect(fixture.view!.outcome, PairingOutcome.cancelledByPeer);
      expect(fixture.view!.peerName, 'Laptop');
      expect(fixture.view!.peerFingerprint, a.fingerprint);
      expect(fixture.coordinator.busy, isFalse);
      expect(fixture.paired.devices, isEmpty);
      expectState(await initiator.wait(), 'cancelled');
      final changes = fixture.views.length;
      fixture.coordinator.dismissOutcome();
      expect(fixture.view, isNull);
      await eventually(() => fixture.views.length == changes + 1);
      expect(fixture.views.last, isNull);
      fixture.coordinator.dismissOutcome();
      await settle();
      expect(fixture.views.length, changes + 1);
    });

    test('pair/cancel with reason expired, sent between 50 and 60 s after the '
        'presentation, ends in expired (RF-90)', () async {
      final fixture = await receiver();
      final initiator = fixture.initiator(a);
      await initiator.begin();
      for (var i = 0; i < 5; i++) {
        fixture.advance(const Duration(seconds: 9));
        expectState(await initiator.wait(), 'pending');
      }
      fixture.advance(const Duration(seconds: 7));
      expect(fixture.view!.phase, PairingPhase.comparing);

      expectState(await initiator.cancel(CancelReason.expired), 'expired');

      expect(fixture.view!.outcome, PairingOutcome.expired);
      expectState(await initiator.wait(), 'expired');
      await settle();
      expect(fixture.events, isEmpty);
    });

    group('C122: the 50 s threshold of a declared expiry (RF-106, RF-90, '
        'N1)', () {
      Future<void> twoMismatchesTenMinutesApart(ReceiverFixture fixture) async {
        fixture.advance(Limits.pairingGlobalWindow);
        await finishWithMismatch(fixture, a);
        fixture.advance(Limits.pairingGlobalWindow);
        await finishWithMismatch(fixture, a);
      }

      Future<RawInitiator> revealedAt(
        ReceiverFixture fixture,
        Duration age,
      ) async {
        final initiator = fixture.initiator(a);
        await initiator.begin(name: 'Laptop');
        fixture.advance(age);
        return initiator;
      }

      test('at 49.999 s it counts as a cancel after the reveal: event, '
          'cancelledByPeer on screen and the streak goes up', () async {
        final fixture = await receiver(ticking: false);
        final initiator = await revealedAt(
          fixture,
          Limits.pairingPeerExpiryAfter - const Duration(milliseconds: 1),
        );

        expectState(await initiator.cancel(CancelReason.expired), 'cancelled');

        expect(fixture.view!.phase, PairingPhase.finished);
        expect(fixture.view!.outcome, PairingOutcome.cancelledByPeer);
        await eventually(() => fixture.events.isNotEmpty);
        expect(
          fixture.events.single,
          isA<PairingAttemptRejected>()
              .having((e) => e.fingerprint, 'fingerprint', a.fingerprint)
              .having(
                (e) => e.cause,
                'cause',
                AttemptCause.cancelledAfterReveal,
              ),
        );
        await twoMismatchesTenMinutesApart(fixture);
        expectRejected(await fixture.initiator(a).start());
      });

      for (final age in [
        Limits.pairingPeerExpiryAfter,
        const Duration(seconds: 55),
      ]) {
        test('at ${age.inMilliseconds} ms it is a genuine expiry: expired, '
            'no event and no count', () async {
          final fixture = await receiver(ticking: false);
          final initiator = await revealedAt(fixture, age);

          expectState(await initiator.cancel(CancelReason.expired), 'expired');

          expect(fixture.view!.outcome, PairingOutcome.expired);
          await settle();
          expect(fixture.events, isEmpty);
          await twoMismatchesTenMinutesApart(fixture);
          expect((await fixture.initiator(a).start())!.status, 200);
        });
      }

      test('before the reveal, an expired cancel at 1 s ends in '
          'cancelledByPeer without a view, an event or a count', () async {
        final fixture = await receiver(ticking: false);
        final initiator = fixture.initiator(a);
        expect((await initiator.start())!.status, 200);
        fixture.advance(const Duration(seconds: 1));

        expectState(await initiator.cancel(CancelReason.expired), 'cancelled');

        expect(fixture.coordinator.busy, isFalse);
        expect(fixture.view, isNull);
        await settle();
        expect(fixture.events, isEmpty);
        await twoMismatchesTenMinutesApart(fixture);
        expect((await fixture.initiator(a).start())!.status, 200);
      });

      test(
        'a clock that goes back between start and cancel counts it',
        () async {
          final fixture = await receiver(ticking: false);
          final initiator = await revealedAt(
            fixture,
            const Duration(seconds: -5),
          );

          expectState(
            await initiator.cancel(CancelReason.expired),
            'cancelled',
          );

          await eventually(() => fixture.events.isNotEmpty);
          expect(
            (fixture.events.single as PairingAttemptRejected).cause,
            AttemptCause.cancelledAfterReveal,
          );
        },
      );
    });

    test('pair/cancel before the reveal frees the receiver and shows '
        'nothing', () async {
      final fixture = await receiver();
      final initiator = fixture.initiator(a);
      expect((await initiator.start())!.status, 200);

      expectState(await initiator.cancel(CancelReason.cancelled), 'cancelled');

      expect(fixture.coordinator.busy, isFalse);
      expect(fixture.view, isNull);
      expect(fixture.views.where((v) => v != null), isEmpty);
    });

    test('pair/cancel while saving does not cancel the save', () async {
      final fixture = await receiver();
      final initiator = fixture.initiator(a);
      await initiator.begin();
      lockFile(fixture.pairedFile);
      fixture.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      final confirming = initiator.confirm();
      await eventually(() => fixture.handledOn(ApiPaths.pairConfirm) == 1);

      expectState(await initiator.cancel(CancelReason.cancelled), 'pending');
      expectState(await confirming, 'cancelled');

      expect(fixture.view!.outcome, PairingOutcome.notSaved);
    });
  });

  group('E277 RF-248 RF-104 RF-106b the receiver cancels while waiting', () {
    bool savingHeld(ReceiverFixture fixture) =>
        fixture.dataDir.existsSync() &&
        fixture.dataDir.listSync().any((e) => e.path.endsWith('.tmp'));

    test('the held pair/wait comes back at once with cancelled, the notice '
        'closes with no result, nothing is saved and no attempt is '
        'reported', () async {
      final fixture = await receiver(pollHold: const Duration(seconds: 8));
      final initiator = fixture.initiator(a);
      await initiator.begin(name: 'Laptop');
      fixture.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      expect(fixture.view!.phase, PairingPhase.waitingPeer);
      final stopwatch = Stopwatch()..start();
      final held = initiator.wait();
      await eventually(() => fixture.handledOn(ApiPaths.pairWait) == 1);
      final changes = fixture.views.length;

      fixture.coordinator.cancelAsReceiver();

      expect(fixture.view, isNull);
      expect(fixture.coordinator.busy, isFalse);
      expectState(await held, 'cancelled');
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 1)));
      expectState(await initiator.confirm(), 'cancelled');
      expectState(await initiator.wait(), 'cancelled');
      expect(fixture.views.skip(changes), everyElement(isNull));
      expect(fixture.views.skip(changes), isNotEmpty);
      expect(fixture.paired.devices, isEmpty);
      expect(fixture.pairedFile.existsSync(), isFalse);
      await settle();
      expect(fixture.events, isEmpty);
      expect(fixture.view, isNull);
    });

    test('a second cancel, or a "matches" after the cancel, changes '
        'nothing', () async {
      final fixture = await receiver();
      final initiator = fixture.initiator(a);
      await initiator.begin();
      fixture.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      fixture.coordinator.cancelAsReceiver();
      await settle();
      final changes = fixture.views.length;

      fixture.coordinator.cancelAsReceiver();
      fixture.coordinator.answerAsReceiver(ReceiverAnswer.matches);

      expectState(await initiator.confirm(), 'cancelled');
      await settle();
      expect(fixture.views.length, changes);
      expect(fixture.view, isNull);
      expect(fixture.paired.devices, isEmpty);
      expect(fixture.events, isEmpty);
    });

    test('before the reveal, while comparing and once finished, cancelling '
        'does nothing', () async {
      final fixture = await receiver();
      fixture.coordinator.cancelAsReceiver();
      expect(fixture.view, isNull);
      expect(fixture.coordinator.busy, isFalse);

      final initiator = fixture.initiator(a);
      expect((await initiator.start())!.status, 200);
      fixture.coordinator.cancelAsReceiver();
      await settle();
      expect(fixture.coordinator.busy, isTrue);
      expect(fixture.view, isNull);
      expect((await initiator.reveal())!.status, 200);
      final comparing = fixture.view;
      expect(comparing!.phase, PairingPhase.comparing);

      fixture.coordinator.cancelAsReceiver();
      expect(fixture.view, comparing);
      expect(fixture.coordinator.busy, isTrue);
      expectState(await initiator.confirm(), 'pending');
      expectState(await initiator.wait(), 'pending');

      expectState(await initiator.cancel(CancelReason.cancelled), 'cancelled');
      final finished = fixture.view;
      expect(finished!.outcome, PairingOutcome.cancelledByPeer);
      fixture.coordinator.cancelAsReceiver();
      expect(fixture.view, finished);
      await settle();
      expect(fixture.events.whereType<PairingAttemptRejected>(), hasLength(1));
      expect(fixture.events.whereType<PairingPaused>(), isEmpty);
    });

    test('[SEG] while saving it does not cancel: a save that fails ends in '
        'notSaved and not in a closed notice', () async {
      final fixture = await receiver();
      final initiator = fixture.initiator(a);
      await initiator.begin();
      lockFile(fixture.pairedFile);
      fixture.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      final confirming = initiator.confirm();
      await eventually(() => fixture.handledOn(ApiPaths.pairConfirm) == 1);
      await eventually(() => savingHeld(fixture), reason: 'saving held');
      final saving = fixture.view;
      expect(saving!.phase, PairingPhase.waitingPeer);

      fixture.coordinator.cancelAsReceiver();

      expect(fixture.view, saving);
      expect(fixture.coordinator.busy, isTrue);
      expectState(await confirming, 'cancelled');
      expect(fixture.view!.outcome, PairingOutcome.notSaved);
      await settle();
      expect(fixture.events.whereType<PairingPaused>(), isEmpty);
    });

    test('[SEG] while saving it does not cancel: a save that goes through '
        'completes the pairing', () async {
      final fixture = await receiver();
      final initiator = fixture.initiator(a);
      await initiator.begin();
      final lock = lockFile(fixture.pairedFile);
      fixture.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      final confirming = initiator.confirm();
      await eventually(() => savingHeld(fixture), reason: 'saving held');
      expect(fixture.view!.phase, PairingPhase.waitingPeer);

      fixture.coordinator.cancelAsReceiver();
      expect(fixture.view!.phase, PairingPhase.waitingPeer);
      lock.release();

      expectState(await confirming, 'paired');
      expect(fixture.paired.isPaired(a.fingerprint), isTrue);
      await eventually(() => fixture.events.isNotEmpty);
      expect(fixture.events.single, isA<PairingCompleted>());
      expectState(await initiator.wait(), 'paired');
    });

    test('three own cancels from one origin, 10 minutes apart so that the '
        'global pause never starts, block that origin with the generic 403 '
        'for 10 minutes after the third (RF-104)', () async {
      final fixture = await receiver();
      final first = fixture.now;
      for (var i = 0; i < 3; i++) {
        fixture.now = first.add(Limits.pairingGlobalWindow * i);
        await finishWithOwnCancel(fixture, a);
      }

      expectRejected(await fixture.initiator(a).start());
      expectRejected(await fixture.initiator(b).start());
      final elsewhere = fixture.initiator(c, from: otherLoopback);
      expect((await elsewhere.start())!.status, 200);
      expectState(await elsewhere.cancel(CancelReason.cancelled), 'cancelled');
      fixture.now = first.add(
        Limits.pairingGlobalWindow * 3 - const Duration(seconds: 1),
      );
      expectRejected(await fixture.initiator(a).start());
      fixture.now = first.add(Limits.pairingGlobalWindow * 3);
      expect((await fixture.initiator(a).start())!.status, 200);
      await settle();
      expect(fixture.events, isEmpty);
    });

    test('two "mismatch" and one own cancel from one origin also block it: '
        'the cancel counts as a "mismatch" (RF-104)', () async {
      final fixture = await receiver();
      final first = fixture.now;
      await finishWithMismatch(fixture, a);
      fixture.now = first.add(Limits.pairingGlobalWindow);
      await finishWithOwnCancel(fixture, a);
      fixture.now = first.add(Limits.pairingGlobalWindow * 2);
      await finishWithMismatch(fixture, a);

      expectRejected(await fixture.initiator(a).start());
      await settle();
      expect(fixture.events, isEmpty);
    });

    test('cancelling and asking again from the same origin at once: the '
        'third cancel pauses the receiver and the next pair/start gets the '
        'paused reply, with one PairingPaused and no attempt '
        'event', () async {
      final fixture = await receiver();
      for (var i = 0; i < 2; i++) {
        await finishWithOwnCancel(fixture, a);
      }
      final third = fixture.initiator(a);
      await third.begin();
      fixture.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      fixture.coordinator.cancelAsReceiver();
      expectState(await third.wait(), 'cancelled');

      expectPaused(await fixture.initiator(a).start());
      expectPaused(await fixture.initiator(b, from: otherLoopback).start());
      await eventually(() => fixture.events.isNotEmpty);
      await settle();
      expect(
        fixture.events.single,
        isA<PairingPaused>().having(
          (e) => e.until,
          'until',
          fixture.now.add(Limits.pairingGlobalWindow),
        ),
      );
    });

    test('own cancels are part of the streak that a completed pairing '
        'resets (RF-106)', () async {
      final fixture = await receiver();
      await finishWithOwnCancel(fixture, b);
      await finishWithOwnCancel(fixture, b);
      await completePairing(fixture, b);
      fixture.advance(Limits.pairingGlobalWindow);
      await finishWithOwnCancel(fixture, b);
      await finishWithOwnCancel(fixture, b);

      expect((await fixture.initiator(b).start())!.status, 200);
    });
  });

  group('saving (RF-93, RF-94, C94)', () {
    test('a save that cannot write ends in notSaved, frees the receiver and '
        'gives no access', () async {
      final fixture = await receiver();
      final initiator = fixture.initiator(a);
      await initiator.begin();
      lockFile(fixture.pairedFile);

      fixture.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      expectState(await initiator.confirm(), 'cancelled');

      expect(fixture.view!.outcome, PairingOutcome.notSaved);
      expect(fixture.coordinator.busy, isFalse);
      expect(fixture.paired.isPaired(a.fingerprint), isFalse);
      await eventually(() => fixture.events.isNotEmpty);
      expect(
        (fixture.events.single as PairingNotSaved).fingerprint,
        a.fingerprint,
      );
      expectState(await initiator.wait(), 'cancelled');
    });

    test('a save that does not finish in time ends in notSaved and the late '
        'write is corrected (C94)', () async {
      final fixture = await receiver(saveTimeout: Duration.zero);
      final initiator = fixture.initiator(a);
      await initiator.begin();
      expect(fixture.pairedFile.existsSync(), isFalse);

      expectState(await initiator.confirm(), 'pending');
      fixture.coordinator.answerAsReceiver(ReceiverAnswer.matches);

      await eventually(() => !fixture.coordinator.busy);
      expect(fixture.view!.outcome, PairingOutcome.notSaved);
      expectState(await initiator.wait(), 'cancelled');
      await eventually(
        () => fileLacks(fixture.pairedFile, a.fingerprint),
        reason: 'corrective write',
      );
      expect(fixture.paired.isPaired(a.fingerprint), isFalse);
      expect(
        (fixture.events.single as PairingNotSaved).fingerprint,
        a.fingerprint,
      );
    });

    test('a device with the same subject cannot be paired during the '
        'pairing: the store refuses it and the save goes on (RF-93)', () async {
      final fixture = await receiver();
      final initiator = fixture.initiator(a);
      await initiator.begin();
      final twin = HandMadeCertificate(a.certificate.commonName);

      await expectLater(
        fixture.paired.replaceAll([
          PairedDevice(
            fingerprint: twin.fingerprint,
            name: 'twin',
            certificatePem: twin.pem,
            relation: PeerRelation.mine,
            pairedAt: DateTime.utc(2026, 10, 21),
          ),
        ]),
        throwsArgumentError,
      );

      fixture.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      expectState(await initiator.confirm(), 'paired');

      expect(fixture.paired.isPaired(a.fingerprint), isTrue);
      expect(fixture.paired.isPaired(twin.fingerprint), isFalse);
    });

    test(
      'an initiator ignored during the pairing makes the save fail',
      () async {
        final fixture = await receiver();
        final initiator = fixture.initiator(a);
        await initiator.begin();
        await fixture.ignored.ignore(a.fingerprint, name: 'x');

        fixture.coordinator.answerAsReceiver(ReceiverAnswer.matches);
        expectState(await initiator.confirm(), 'cancelled');

        expect(fixture.view!.outcome, PairingOutcome.failed);
        expect(fixture.paired.isPaired(a.fingerprint), isFalse);
        await eventually(() => fixture.events.isNotEmpty);
        expect(
          (fixture.events.single as PairingFailed).fingerprint,
          a.fingerprint,
        );
      },
    );

    test('unpairing the device during its re-pairing ends in failed, keeps '
        'nothing and does not turn it into a new pairing (Q-8)', () async {
      final fixture = await receiver(pairedWith: [a]);
      expect(
        fixture.paired.deviceOf(a.fingerprint)!.relation,
        PeerRelation.mine,
      );
      final initiator = fixture.initiator(a);
      await initiator.begin();
      expect(fixture.view!.alreadyPaired, isTrue);
      expect(await fixture.paired.remove(a.fingerprint), isTrue);
      expect(fixture.paired.isPaired(a.fingerprint), isFalse);

      fixture.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      expectState(await initiator.confirm(), 'cancelled');

      expect(fixture.view!.phase, PairingPhase.finished);
      expect(fixture.view!.outcome, PairingOutcome.failed);
      expect(fixture.coordinator.busy, isFalse);
      expect(fixture.paired.isPaired(a.fingerprint), isFalse);
      expect(fixture.paired.devices, isEmpty);
      await eventually(() => fixture.events.isNotEmpty);
      expect(fixture.events.whereType<PairingCompleted>(), isEmpty);
      expect(
        (fixture.events.single as PairingFailed).fingerprint,
        a.fingerprint,
      );
      expectState(await initiator.wait(), 'cancelled');
    });

    test('control: a re-pairing that stays paired ends in paired with '
        'isNew false and keeps the relation (Q-8)', () async {
      final fixture = await receiver(pairedWith: [a]);
      final initiator = fixture.initiator(a);
      await initiator.begin();

      fixture.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      expectState(await initiator.confirm(), 'paired');

      expect(
        fixture.paired.deviceOf(a.fingerprint)!.relation,
        PeerRelation.mine,
      );
      await eventually(() => fixture.events.isNotEmpty);
      expect((fixture.events.single as PairingCompleted).isNew, isFalse);
    });

    test('a not saved result survives a new notice: the view is replaced but '
        'the event stays (Q-9)', () async {
      final fixture = await receiver();
      final first = fixture.initiator(a);
      await first.begin();
      final lock = lockFile(fixture.pairedFile);
      fixture.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      expectState(await first.confirm(), 'cancelled');
      expect(fixture.view!.outcome, PairingOutcome.notSaved);
      lock.release();

      await fixture.initiator(b, from: otherLoopback).begin();

      expect(fixture.view!.phase, PairingPhase.comparing);
      expect(fixture.view!.peerFingerprint, b.fingerprint);
      expect(fixture.events, hasLength(1));
      expect(
        (fixture.events.single as PairingNotSaved).fingerprint,
        a.fingerprint,
      );
    });

    test('a list that fills during the pairing makes the save fail', () async {
      final crowd = [for (var i = 0; i < 32; i++) DeviceIdentity.generate()];
      final fixture = await receiver(pairedWith: crowd.take(31));
      final initiator = fixture.initiator(a);
      await initiator.begin();
      await fixture.pairWith([crowd.last]);

      fixture.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      expectState(await initiator.confirm(), 'cancelled');

      expect(fixture.view!.outcome, PairingOutcome.failed);
      expect(fixture.paired.devices, hasLength(32));
      expect(fixture.paired.isPaired(a.fingerprint), isFalse);
      await eventually(() => fixture.events.isNotEmpty);
      expect(
        (fixture.events.single as PairingFailed).fingerprint,
        a.fingerprint,
      );
    });

    test('saving is not cancelled by the network (C102)', () async {
      final fixture = await receiver();
      final initiator = fixture.initiator(a);
      await initiator.begin();
      expectState(await initiator.confirm(), 'pending');

      fixture.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      fixture.coordinator.interfacesChanged(const {});

      await eventually(() => fixture.paired.isPaired(a.fingerprint));
      expectState(await initiator.wait(), 'paired');
      await eventually(() => fixture.events.isNotEmpty);
      expect((fixture.events.single as PairingCompleted).isNew, isTrue);
      expect(showsNewPairing(fixture.view, peer: a.fingerprint), isTrue);
    });
  });

  group('same subject as a paired device (RF-93, C50)', () {
    test('the same common name in UTF8String or in capitals with another key '
        'is rejected and the paired device stays intact', () async {
      final paired = DeviceIdentity.generate();
      final sharedName = paired.certificate.commonName;
      final fixture = await receiver(pairedWith: [paired]);
      final utf8Twin = HandMadeCertificate(sharedName, utf8CommonName: true);
      final upper = HandMadeCertificate(sharedName.toUpperCase());
      expect(utf8Twin.fingerprint, isNot(paired.fingerprint));

      expectRejected(
        await fixture
            .initiator(a)
            .start(
              certificatePem: utf8Twin.pem,
              signerFingerprint: utf8Twin.fingerprint,
              sign: utf8Twin.sign,
            ),
      );
      expectRejected(
        await fixture
            .initiator(a)
            .start(
              certificatePem: upper.pem,
              signerFingerprint: upper.fingerprint,
              sign: upper.sign,
            ),
      );

      expect(fixture.view, isNull);
      expect(fixture.paired.devices.single.fingerprint, paired.fingerprint);
      expect(fixture.paired.devices.single.relation, PeerRelation.mine);
      expect((await fixture.initiator(paired).start())!.status, 200);
    });
  });
}
