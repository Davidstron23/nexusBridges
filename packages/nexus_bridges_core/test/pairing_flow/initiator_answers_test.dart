import 'dart:async';

import 'package:nexus_bridges_core/src/identity/certificate_parser.dart';
import 'package:nexus_bridges_core/src/identity/identity.dart';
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

  group('the receiver is paused (C111, RF-106b)', () {
    test('three "does not match" on B pause it: the next attempt of A ends '
        'in paused at once, free and without pair/cancel', () async {
      final (a, b) = await twoStacks();
      for (var i = 0; i < 3; i++) {
        await begin(a, b);
        b.coordinator.answerAsReceiver(ReceiverAnswer.mismatch);
        await outcomeOf(a, PairingOutcome.cancelledByPeer);
        a.coordinator.dismissOutcome();
      }
      await waitUntil(
        () => b.events.whereType<PairingPaused>().isNotEmpty,
        reason: 'B paused',
      );
      final startsBefore = b.handledOn(ApiPaths.pairStart);
      final cancelsBefore = b.handledOn(ApiPaths.pairCancel);

      expect(a.coordinator.tryPair(a.targetOf(b)), PairStart.started);
      await outcomeOf(a, PairingOutcome.paused);

      expect(a.view!.phase, PairingPhase.finished);
      expect(a.view!.code, isNull);
      expect(a.coordinator.busy, isFalse);
      expect(b.handledOn(ApiPaths.pairStart), startsBefore + 1);
      await pause();
      expect(b.handledOn(ApiPaths.pairCancel), cancelsBefore);
      expect(b.handledOn(ApiPaths.pairReveal), 3);
      expect(b.events.whereType<PairingPaused>(), hasLength(1));
      expect(a.paired.devices, isEmpty);
    });

    for (final (label, body) in <(String, Map<String, Object?>)>[
      ('rate_limited', {'error': 'rate_limited'}),
      ('paused with one key too many', {'error': 'paused', 'x': 1}),
    ]) {
      test('a 429 $label from the pair/start of B: failed', () async {
        final (a, b) = await twoStacks();
        b.wrappers[ApiPaths.pairStart] = (call, inner) async =>
            ApiReply(429, body);

        expect(a.coordinator.tryPair(a.targetOf(b)), PairStart.started);
        await outcomeOf(a, PairingOutcome.failed);

        expect(a.coordinator.busy, isFalse);
        await pause();
        expect(b.handledOn(ApiPaths.pairCancel), 0);
      });
    }
  });

  group('answers to start, reveal and wait', () {
    Future<void> startEndsIn(FakeAnswer answer, PairingOutcome outcome) async {
      final a = await stackA();
      final fake = await fakeB();
      fake.handlers[ApiPaths.pairStart] = (_) => answer;
      expect(a.coordinator.tryPair(fakeTarget(a, fake)), PairStart.started);
      await outcomeOf(a, outcome);
      expect(a.view!.phase, PairingPhase.finished);
      expect(a.view!.code, isNull);
      expect(a.coordinator.busy, isFalse);
      await pause();
      expect(fake.count(ApiPaths.pairReveal), 0);
      expect(fake.count(ApiPaths.pairCancel), 0);
      expect(a.events, isEmpty);
      expectCleanLogs(a);
    }

    test('start without answer: failed', () async {
      await startEndsIn(const FakeAnswer.drop(), PairingOutcome.failed);
    });

    test('start 403: rejected (RF-75)', () async {
      await startEndsIn(
        const FakeAnswer(403, {'error': 'rejected'}),
        PairingOutcome.rejected,
      );
    });

    test('start 409: busy (RF-76)', () async {
      await startEndsIn(
        const FakeAnswer(409, {'error': 'busy'}),
        PairingOutcome.busy,
      );
    });

    test('start 429 with exactly {"error":"paused"}: paused (RF-106b, '
        'C111)', () async {
      await startEndsIn(
        const FakeAnswer(429, {'error': 'paused'}),
        PairingOutcome.paused,
      );
    });

    test('start 429 rate_limited: failed (C111)', () async {
      await startEndsIn(
        const FakeAnswer(429, {'error': 'rate_limited'}),
        PairingOutcome.failed,
      );
    });

    test('start 429 paused with one key too many: failed (C111)', () async {
      await startEndsIn(
        const FakeAnswer(429, {'error': 'paused', 'x': 1}),
        PairingOutcome.failed,
      );
    });

    test('start 200 with the paused body: failed (C111)', () async {
      await startEndsIn(
        const FakeAnswer(200, {'error': 'paused'}),
        PairingOutcome.failed,
      );
    });

    test('start 500: failed', () async {
      await startEndsIn(
        const FakeAnswer(500, {'error': 'internal'}),
        PairingOutcome.failed,
      );
    });

    test('start 200 with an unreadable body: failed', () async {
      await startEndsIn(
        const FakeAnswer(200, {'session': 'nope'}),
        PairingOutcome.failed,
      );
    });

    test('start 200 that is not JSON: failed', () async {
      await startEndsIn(
        const FakeAnswer.raw(200, 'not json'),
        PairingOutcome.failed,
      );
    });

    test(
      'start sends a correct presentation signed for this receiver',
      () async {
        final a = await stackA();
        final fake = await fakeB();
        fake.handlers[ApiPaths.pairStart] = (_) =>
            const FakeAnswer(403, {'error': 'rejected'});
        a.coordinator.tryPair(fakeTarget(a, fake));
        await outcomeOf(a, PairingOutcome.rejected);
        final body = fake.callsTo(ApiPaths.pairStart).single.body;
        expect(body.keys.toSet(), {
          'protocol',
          'certificate',
          'name',
          'deviceType',
          'commitment',
          'proof',
        });
        expect(body['certificate'], ia.certificate.pem);
        expect(body['name'], 'Stack A');
        expect(body['deviceType'], 'desktop');
        expect(
          fake.callsTo(ApiPaths.pairStart).single.clientFingerprint,
          isNull,
        );
      },
    );

    Future<void> revealEndsIn(
      FakeAnswer answer,
      PairingOutcome outcome, {
      required int cancels,
    }) async {
      final a = await stackA();
      final fake = await fakeB();
      fake.handlers[ApiPaths.pairReveal] = (_) => answer;
      a.coordinator.tryPair(fakeTarget(a, fake));
      await outcomeOf(a, outcome);
      expect(a.view!.code, isNull);
      if (cancels > 0) {
        await waitUntil(() => fake.count(ApiPaths.pairCancel) == cancels);
      }
      await pause();
      expect(fake.count(ApiPaths.pairCancel), cancels);
      for (final cancel in fake.callsTo(ApiPaths.pairCancel)) {
        expect(cancel.body['session'], toHex(fake.session));
      }
      expect(fake.count(ApiPaths.pairWait), 0);
      expect(a.paired.devices, isEmpty);
      expect(a.events, isEmpty);
    }

    test('reveal without answer: lost and one best-effort cancel with the '
        'session (Q-3)', () async {
      await revealEndsIn(
        const FakeAnswer.drop(),
        PairingOutcome.lost,
        cancels: 1,
      );
    });

    test('reveal 403: rejected', () async {
      await revealEndsIn(
        const FakeAnswer(403, {'error': 'rejected'}),
        PairingOutcome.rejected,
        cancels: 0,
      );
    });

    test('reveal 404: rejected', () async {
      await revealEndsIn(
        const FakeAnswer(404, {'error': 'not_found'}),
        PairingOutcome.rejected,
        cancels: 0,
      );
    });

    test('reveal 200 with an unreadable body: one cancel and failed', () async {
      await revealEndsIn(
        const FakeAnswer(200, {'nonce': 'short'}),
        PairingOutcome.failed,
        cancels: 1,
      );
    });

    test('reveal with a number that does not match the commitment: one cancel and failed (SEC-13)', () async {
      final other = List<int>.filled(32, 7);
      await revealEndsIn(
        FakeAnswer(200, {
          'nonce': other.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
        }),
        PairingOutcome.failed,
        cancels: 1,
      );
    });

    Future<void> waitEndsIn(
      FakeAnswer answer,
      PairingOutcome outcome, {
      int cancels = 0,
    }) async {
      final a = await stackA();
      final fake = await fakeB();
      fake.handlers[ApiPaths.pairWait] = (_) async {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        return answer;
      };
      await fakeComparing(a, fake);
      await outcomeOf(a, outcome);
      expect(a.coordinator.busy, isFalse);
      expect(a.paired.devices, isEmpty);
      if (cancels > 0) {
        await waitUntil(() => fake.count(ApiPaths.pairCancel) == cancels);
      }
      await pause();
      expect(fake.count(ApiPaths.pairCancel), cancels);
      for (final cancel in fake.callsTo(ApiPaths.pairCancel)) {
        expect(cancel.body['session'], toHex(fake.session));
        expect(cancel.body['reason'], 'cancelled');
      }
      expect(a.events, isEmpty);
    }

    test('wait 404: cancelledByPeer', () async {
      await waitEndsIn(
        const FakeAnswer(404, {'error': 'not_found'}),
        PairingOutcome.cancelledByPeer,
      );
    });

    test('wait cancelled: cancelledByPeer', () async {
      await waitEndsIn(
        FakeAnswer.state('cancelled'),
        PairingOutcome.cancelledByPeer,
      );
    });

    test('wait expired: expired', () async {
      await waitEndsIn(FakeAnswer.state('expired'), PairingOutcome.expired);
    });

    test('wait 500: lost and one best-effort cancel (Q-3)', () async {
      await waitEndsIn(
        const FakeAnswer(500, {'error': 'internal'}),
        PairingOutcome.lost,
        cancels: 1,
      );
    });

    test(
      'wait without answer: lost and one best-effort cancel (Q-3)',
      () async {
        await waitEndsIn(
          const FakeAnswer.drop(),
          PairingOutcome.lost,
          cancels: 1,
        );
      },
    );

    test('wait with an unreadable state: lost and one best-effort cancel '
        '(Q-3)', () async {
      await waitEndsIn(
        const FakeAnswer(200, {'state': 'maybe'}),
        PairingOutcome.lost,
        cancels: 1,
      );
    });

    test('wait pending keeps polling', () async {
      final a = await PairingStack.start(
        identity: ia,
        address: loopback,
        name: 'Stack A',
        confirmRetry: const Duration(milliseconds: 100),
      );
      final fake = await fakeB();
      await fakeComparing(a, fake);
      await waitUntil(() => fake.count(ApiPaths.pairWait) >= 4);
      expect(a.view!.phase, PairingPhase.comparing);
    });
  });

  group('receiver identity (RF-82, RF-122, C50, RF-93)', () {
    test(
      'a server with another fingerprint: failed and nothing reaches it',
      () async {
        final (a, b) = await twoStacks();
        a.coordinator.tryPair(a.targetOf(b, fingerprint: ix.fingerprint));
        await outcomeOf(a, PairingOutcome.failed);
        await pause();
        expect(b.handledTotal, 0);
        expect(b.view, isNull);
        expect(b.coordinator.busy, isFalse);
        expectCleanLogs(a);
      },
    );

    test('a receiver certificate with the right fingerprint that the parser rejects: failed, nothing sent', () async {
      final oversized = OversizedCertificate();
      expect(oversized.pem.length, greaterThan(4096));
      expect(parseCertificate(oversized.der).commonName, isNotEmpty);
      expect(PeerCertificate.tryParse(oversized.pem), isNull);
      expect(PeerCertificate.fromDer(oversized.der), isNull);
      final a = await stackA();
      final fake = await FakeReceiver.start(
        fingerprint: oversized.fingerprint,
        context: oversized.serverContext,
      );
      a.coordinator.tryPair(fakeTarget(a, fake));
      await outcomeOf(a, PairingOutcome.failed);
      await pause();
      expect(fake.calls, isEmpty);
    });

    test('a paired device with the subject of the receiver and another key '
        'cannot be stored, so the pairing with the real receiver goes on '
        '(RF-93)', () async {
      final (a, b) = await twoStacks();
      final impostor = impostorWithNameOf(ib, DateTime.utc(2026, 10, 20));
      expect(PeerCertificate.tryParse(impostor.certificatePem), isNull);
      await expectLater(a.paired.replaceAll([impostor]), throwsArgumentError);
      expect(a.paired.devices, isEmpty);

      await begin(a, b);

      expect(a.view!.peerFingerprint, b.fingerprint);
      a.coordinator.cancelAsInitiator();
      await outcomeOf(b, PairingOutcome.cancelledByPeer);
    });
  });

  group('one pairing at a time (C55, C98, C99, RF-70)', () {
    test(
      'tryPair while the initiator is busy: busy and the view does not change',
      () async {
        final (a, b) = await twoStacks();
        final c = await stackC();
        await begin(a, b);
        final before = a.view;
        final emitted = a.views.length;
        expect(a.coordinator.tryPair(a.targetOf(c)), PairStart.busy);
        expect(a.view, before);
        await pause();
        expect(a.views.length, emitted);
        expect(c.handledTotal, 0);
      },
    );

    test(
      'tryPair while this device is a receiver: busy and nothing sent',
      () async {
        final (a, b) = await twoStacks();
        final c = await stackC();
        await begin(c, a);
        final before = a.view;
        expect(before!.role, PairingRole.receiver);
        expect(a.coordinator.tryPair(a.targetOf(b)), PairStart.busy);
        expect(a.view, before);
        await pause();
        expect(b.handledTotal, 0);
      },
    );

    test('two tryPair in the same turn: started then busy', () async {
      final (a, b) = await twoStacks();
      final c = await stackC();
      expect(a.coordinator.tryPair(a.targetOf(b)), PairStart.started);
      expect(a.coordinator.tryPair(a.targetOf(c)), PairStart.busy);
      expect(a.view!.peerFingerprint, b.fingerprint);
      await bothComparing(a, b);
      expect(c.handledTotal, 0);
    });

    test('a reserved initiator answers 409 to an incoming start', () async {
      final a = await stackA();
      final c = await stackC();
      final fake = await fakeB();
      fake.handlers[ApiPaths.pairStart] = (_) => fake.hang();
      expect(a.coordinator.tryPair(fakeTarget(a, fake)), PairStart.started);
      expect(c.coordinator.tryPair(c.targetOf(a)), PairStart.started);
      await outcomeOf(c, PairingOutcome.busy);
      expect(a.handledOn(ApiPaths.pairStart), 1);
      expect(a.view!.role, PairingRole.initiator);
      expect(a.view!.phase, PairingPhase.connecting);
    });

    test(
      'pressing at the same time on both sides: both busy, nothing saved',
      () async {
        final (a, b) = await twoStacks();
        expect(a.coordinator.tryPair(a.targetOf(b)), PairStart.started);
        expect(b.coordinator.tryPair(b.targetOf(a)), PairStart.started);
        await outcomeOf(a, PairingOutcome.busy);
        await outcomeOf(b, PairingOutcome.busy);
        expect(a.paired.devices, isEmpty);
        expect(b.paired.devices, isEmpty);
      },
      retry: 2,
    );

    test('an open finished view is replaced by tryPair', () async {
      final a = await stackA();
      final fake = await fakeB();
      fake.handlers[ApiPaths.pairStart] = (call) => call.index == 1
          ? const FakeAnswer(403, {'error': 'rejected'})
          : fake.hang();
      a.coordinator.tryPair(fakeTarget(a, fake));
      await outcomeOf(a, PairingOutcome.rejected);
      expect(a.coordinator.busy, isFalse);
      expect(a.coordinator.tryPair(fakeTarget(a, fake)), PairStart.started);
      expect(a.view!.phase, PairingPhase.connecting);
      expect(a.view!.outcome, isNull);
    });

    test('an open receiver result is replaced by tryPair', () async {
      final (a, b) = await twoStacks();
      final c = await stackC();
      await begin(c, a);
      c.coordinator.cancelAsInitiator();
      await outcomeOf(a, PairingOutcome.cancelledByPeer);
      expect(a.view!.role, PairingRole.receiver);
      expect(a.coordinator.tryPair(a.targetOf(b)), PairStart.started);
      expect(a.view!.role, PairingRole.initiator);
      expect(a.view!.phase, PairingPhase.connecting);
      await bothComparing(a, b);
    });

    test(
      'a receiver pairing in course takes the view over an initiator result',
      () async {
        final a = await stackA();
        final c = await stackC();
        final fake = await fakeB();
        fake.handlers[ApiPaths.pairStart] = (_) =>
            const FakeAnswer(403, {'error': 'rejected'});
        a.coordinator.tryPair(fakeTarget(a, fake));
        await outcomeOf(a, PairingOutcome.rejected);
        await begin(c, a);
        expect(a.view!.role, PairingRole.receiver);
        expect(a.view!.phase, PairingPhase.comparing);
        c.coordinator.cancelAsInitiator();
        await outcomeOf(a, PairingOutcome.cancelledByPeer);
        expect(a.view!.role, PairingRole.receiver);
        a.coordinator.dismissOutcome();
        expect(a.view, isNull);
      },
    );
  });
}
