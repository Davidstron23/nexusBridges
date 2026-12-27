import 'dart:async';

import 'package:nexus_bridges_core/src/pairing_flow/pairing_flow.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/server/server.dart';
import 'package:test/test.dart';

import '../server/api_server_harness.dart';
import 'initiator_harness.dart';
import 'receiver_harness.dart' show showsNewPairing;
import 'initiator_support.dart';

void main() {
  setUpAll(prepareInitiatorIdentities);

  group('confirm retries (C101, RF-87)', () {
    Future<void> retriedAfterFirst(ApiReply Function() first) async {
      final (a, b) = await twoStacks();
      b.wrappers[ApiPaths.pairConfirm] = (call, inner) async {
        if (b.handledOn(ApiPaths.pairConfirm) == 1) return first();
        return inner(call);
      };
      await begin(a, b);
      b.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      await waitUntil(() => b.view?.phase == PairingPhase.waitingPeer);
      a.coordinator.answerAsInitiator(matches: true);
      await waitUntil(
        () =>
            a.paired.isPaired(b.fingerprint) &&
            b.paired.isPaired(a.fingerprint),
        reason: 'both paired',
      );
      final confirms = b.calls[ApiPaths.pairConfirm]!;
      expect(confirms, hasLength(2));
      expect(
        confirms[1].at.difference(confirms[0].at),
        greaterThanOrEqualTo(const Duration(milliseconds: 900)),
      );
    }

    test('a 500 is resent after 1 s and both end paired', () async {
      await retriedAfterFirst(() => throw StateError('boom'));
    });

    test('a 429 is resent after 1 s and both end paired', () async {
      await retriedAfterFirst(
        () => ApiReply(429, const {'error': 'too_many_requests'}),
      );
    });

    test('no answer and 503 are resent each second until paired', () async {
      final a = await stackA();
      final fake = await fakeB();
      fake.handlers[ApiPaths.pairConfirm] = (call) => switch (call.index) {
        1 => const FakeAnswer.drop(),
        2 => const FakeAnswer(503, {'error': 'unavailable'}),
        _ => FakeAnswer.state('paired'),
      };
      await fakeComparing(a, fake);
      a.coordinator.answerAsInitiator(matches: true);
      await waitUntil(
        () => a.paired.isPaired(fake.fingerprint),
        reason: 'initiator paired',
      );
      final confirms = fake.callsTo(ApiPaths.pairConfirm);
      expect(confirms, hasLength(3));
      for (var i = 1; i < confirms.length; i++) {
        expect(
          confirms[i].at.difference(confirms[i - 1].at),
          greaterThanOrEqualTo(const Duration(milliseconds: 900)),
        );
      }
      await waitUntil(() => a.completions.isNotEmpty, reason: 'completed');
      expect(a.completions.single.isNew, isTrue);
      expect(showsNewPairing(a.view, peer: fake.fingerprint), isTrue);
      expect(fake.count(ApiPaths.pairCancel), 0);
    });

    test('retries stop when the session ends', () async {
      final a = await stackA();
      final fake = await fakeB();
      fake.handlers[ApiPaths.pairConfirm] = (_) =>
          const FakeAnswer(500, {'error': 'internal'});
      var ended = false;
      fake.handlers[ApiPaths.pairWait] = (_) async {
        await Future<void>.delayed(const Duration(milliseconds: 100));
        return ended
            ? FakeAnswer.state('cancelled')
            : FakeAnswer.state('pending');
      };
      await fakeComparing(a, fake);
      a.coordinator.answerAsInitiator(matches: true);
      await waitUntil(
        () => fake.count(ApiPaths.pairConfirm) >= 2,
        reason: 'confirm resent',
      );
      ended = true;
      await outcomeOf(a, PairingOutcome.cancelledByPeer);
      final confirms = fake.count(ApiPaths.pairConfirm);
      expect(confirms, greaterThanOrEqualTo(2));
      await pause(const Duration(milliseconds: 1500));
      expect(fake.count(ApiPaths.pairConfirm), confirms);
    });

    Future<void> failsWithOneCancel(int status) async {
      final (a, b) = await twoStacks();
      b.wrappers[ApiPaths.pairConfirm] = (call, inner) async =>
          ApiReply(status, const {'error': 'bad_request'});
      await begin(a, b);
      b.coordinator.answerAsReceiver(ReceiverAnswer.matches);
      await waitUntil(() => b.view?.phase == PairingPhase.waitingPeer);
      a.coordinator.answerAsInitiator(matches: true);
      await outcomeOf(a, PairingOutcome.failed);
      await outcomeOf(b, PairingOutcome.cancelledByPeer);
      await pause(const Duration(milliseconds: 1500));
      expect(b.handledOn(ApiPaths.pairConfirm), 1);
      expect(b.handledOn(ApiPaths.pairCancel), 1);
      expect(a.paired.devices, isEmpty);
      expect(b.paired.devices, isEmpty);
    }

    test(
      'a 400 ends in failed with a single cancel and nothing saved',
      () async {
        await failsWithOneCancel(400);
      },
    );

    test('another 4xx (403) ends in failed with a single cancel', () async {
      await failsWithOneCancel(403);
    });

    test('a 404 ends in cancelledByPeer', () async {
      final (a, b) = await twoStacks();
      b.wrappers[ApiPaths.pairConfirm] = (call, inner) async =>
          ApiReply(404, const {'error': 'not_found'});
      await begin(a, b);
      a.coordinator.answerAsInitiator(matches: true);
      await outcomeOf(a, PairingOutcome.cancelledByPeer);
      expect(a.paired.devices, isEmpty);
    });

    Future<void> fakeConfirmFails(FakeAnswer answer) async {
      final a = await stackA();
      final fake = await fakeB();
      fake.handlers[ApiPaths.pairConfirm] = (_) => answer;
      await fakeComparing(a, fake);
      a.coordinator.answerAsInitiator(matches: true);
      await outcomeOf(a, PairingOutcome.failed);
      await pause();
      expect(fake.count(ApiPaths.pairConfirm), 1);
      expect(fake.count(ApiPaths.pairCancel), 1);
      expect(a.paired.devices, isEmpty);
      expect(a.completions, isEmpty);
    }

    test(
      'a 200 with an unreadable state is treated as cancel and failed',
      () async {
        await fakeConfirmFails(const FakeAnswer(200, {'state': 'weird'}));
      },
    );

    test('a 2xx other than 200 is treated as cancel and failed', () async {
      await fakeConfirmFails(const FakeAnswer(201, {'state': 'paired'}));
    });

    test('confirm answered cancelled or expired ends the pairing', () async {
      final a = await stackA();
      final fake = await fakeB();
      fake.handlers[ApiPaths.pairConfirm] = (_) => FakeAnswer.state('expired');
      await fakeComparing(a, fake);
      a.coordinator.answerAsInitiator(matches: true);
      await outcomeOf(a, PairingOutcome.expired);
      expect(a.paired.devices, isEmpty);
    });
  });

  group('close (no timers, no requests left)', () {
    test('close while comparing sends the cancel within 1 s', () async {
      final (a, b) = await twoStacks(pollHoldB: const Duration(seconds: 6));
      await begin(a, b);
      final stopwatch = Stopwatch()..start();
      await a.coordinator.close();
      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 1500)));
      expect(b.handledOn(ApiPaths.pairCancel), 1);
      await outcomeOf(b, PairingOutcome.cancelledByPeer);
      expect(a.view, isNull);
      expect(a.coordinator.busy, isFalse);
    });

    test('close waits for a hanging cancel at most about 1 s', () async {
      final a = await stackA();
      final fake = await fakeB();
      fake.handlers[ApiPaths.pairCancel] = (_) => fake.hang();
      await fakeComparing(a, fake);
      final stopwatch = Stopwatch()..start();
      await a.coordinator.close();
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 2)));
      expect(fake.count(ApiPaths.pairCancel), 1);
    });

    test(
      'close leaves no timers from the initiator, the link or the transport',
      () async {
        final timers = ZoneTimers();
        await runZoned(() async {
          final a = await stackA();
          final fake = await fakeB();
          final silent = await SilentListener.start(otherLoopback);
          fake.handlers[ApiPaths.pairConfirm] = (_) =>
              const FakeAnswer(500, {'error': 'internal'});
          fake.handlers[ApiPaths.pairWait] = (_) => const FakeAnswer.hold();
          await fakeComparing(a, fake);
          a.coordinator.answerAsInitiator(matches: true);
          await waitUntil(() => fake.count(ApiPaths.pairConfirm) >= 1);
          await pause(const Duration(milliseconds: 200));
          final check = a.coordinator.checkPeer(
            a.targetAt(otherLoopback, silent.port, fingerprint: ib.fingerprint),
          );
          await waitUntil(() => silent.accepted.isNotEmpty);
          expect(timers.activeBy('raw_https.dart'), greaterThan(0));
          expect(timers.activeBy('initiator.dart'), greaterThan(0));
          final stopwatch = Stopwatch()..start();
          await a.coordinator.close();
          expect(await check, PeerStatus.unknown);
          expect(
            stopwatch.elapsed,
            lessThan(const Duration(milliseconds: 1500)),
          );
          await pause(const Duration(milliseconds: 100));
          expect(timers.activeBy('initiator.dart'), 0);
          expect(timers.activeBy('peer_link.dart'), 0);
          expect(timers.activeBy('raw_https.dart'), 0);
          expect(timers.activeBy('pairing_flow.dart'), 0);
          expect(fake.heldOpened, greaterThan(0));
          await waitUntil(
            () =>
                fake.heldClosed == fake.heldOpened &&
                silent.closedByPeer == silent.accepted.length,
            reason: 'no open requests',
          );
        }, zoneSpecification: timers.specification);
        expect(timers.createdBy('pairing_flow.dart'), greaterThan(0));
      },
    );

    test('after close nothing starts and close can be called again', () async {
      final (a, b) = await twoStacks();
      await a.coordinator.close();
      await a.coordinator.close();
      expect(a.coordinator.tryPair(a.targetOf(b)), PairStart.busy);
      expect(await a.coordinator.checkPeer(a.targetOf(b)), PeerStatus.unknown);
      expect(await a.coordinator.notifyUnpaired(a.targetOf(b)), isFalse);
      await pause();
      expect(b.handledTotal, 0);
    });
  });
}
