import 'dart:io';

import 'package:nexus_bridges_core/src/pairing/pairing.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/transfer/transfer.dart';
import 'package:test/test.dart';

import 'transfer_stacks_harness.dart';
import 'sender_support.dart';

void main() {
  group('E111 RF-153 waiting for the decision', () {
    test(
      'a foreign receiver warns and the sender waits until it accepts',
      () async {
        final (a, b) = await pairOfStacks(
          senderAtReceiver: PeerRelation.foreign,
        );
        final stopwatch = Stopwatch()..start();
        final arrivals = <Duration>[];
        b.wrappers[ApiPaths.transferWait] = (call, inner) {
          arrivals.add(stopwatch.elapsed);
          return inner(call);
        };
        final path = await a.sourceFile('informe.pdf', bytesOf(1536));
        expect(await a.send(b, path), SendStart.started);
        await a.phase(OutgoingPhase.waiting);
        await eventually(() => b.incoming?.stage == IncomingStage.warning);
        final waiting = a.outgoing!;
        expect(waiting.size, 1536);
        expect(waiting.cancelling, isFalse);
        expect(waiting.peerName, 'Sobremesa');
        await eventually(
          () => arrivals.length >= 3,
          reason: 'three waits while the warning is open',
        );
        expect(a.outgoing!.phase, OutgoingPhase.waiting);
        expect(a.lastSent, isNull);
        for (var i = 1; i < arrivals.length; i++) {
          expect(
            arrivals[i] - arrivals[i - 1],
            greaterThan(const Duration(milliseconds: 900)),
            reason: 'gap between wait ${i - 1} and wait $i',
          );
        }
        b.coordinator.answerWarning(b.incoming!.sessionId, accept: true);
        final result = await a.sentResult();
        expect(result.outcome, TransferOutcome.saved);
        expect(a.phasesSeen, contains(OutgoingPhase.uploading));
        expect(b.lastReceived!.outcome, TransferOutcome.saved);
        expect(a.coordinator.sending, isFalse);
      },
    );

    test('a declined warning ends as declined on both', () async {
      final (a, b) = await pairOfStacks(senderAtReceiver: PeerRelation.foreign);
      final path = await a.sourceFile('informe.pdf', bytesOf(1536));
      expect(await a.send(b, path), SendStart.started);
      await a.phase(OutgoingPhase.waiting);
      await eventually(() => b.incoming?.stage == IncomingStage.warning);
      b.coordinator.answerWarning(b.incoming!.sessionId, accept: false);
      final result = await a.sentResult();
      expect(result.outcome, TransferOutcome.declined);
      expect(result.outcome.kind, TransferResultKind.rejected);
      expect(b.lastReceived!.outcome, TransferOutcome.declined);
    });

    test('a warning nobody answers ends as unanswered', () async {
      final (a, b) = await pairOfStacks(senderAtReceiver: PeerRelation.foreign);
      final path = await a.sourceFile('informe.pdf', bytesOf(1536));
      expect(await a.send(b, path), SendStart.started);
      await a.phase(OutgoingPhase.waiting);
      await eventually(() => b.incoming?.stage == IncomingStage.warning);
      b.clock.advance(Limits.transferPromptTimeout);
      expect((await a.sentResult()).outcome, TransferOutcome.unanswered);
    });

    test('a receiver busy with another send ends as busy', () async {
      final (a, b) = await pairOfStacks(senderAtReceiver: PeerRelation.foreign);
      final c = await TransferStack.start(name: 'C', address: hostC);
      await link(c, b);
      final pathA = await a.sourceFile('informe.pdf', bytesOf(1536));
      final pathC = await c.sourceFile('otro.pdf', bytesOf(1536));
      expect(await a.send(b, pathA), SendStart.started);
      await a.phase(OutgoingPhase.waiting);
      expect(await c.send(b, pathC), SendStart.started);
      expect((await c.sentResult()).outcome, TransferOutcome.busy);
      expect(a.outgoing!.phase, OutgoingPhase.waiting);
    });

    test('a recent rejection ends as declined without a new warning', () async {
      final (a, b) = await pairOfStacks(senderAtReceiver: PeerRelation.foreign);
      final path = await a.sourceFile('informe.pdf', bytesOf(1536));
      expect(await a.send(b, path), SendStart.started);
      await eventually(() => b.incoming?.stage == IncomingStage.warning);
      b.coordinator.answerWarning(b.incoming!.sessionId, accept: false);
      final first = await a.sentResult();
      final warnings = b.incomingSeen.length;
      expect(await a.send(b, path), SendStart.started);
      final second = await a.sentResult(after: first);
      expect(second.outcome, TransferOutcome.declined);
      await settle();
      expect(b.incomingSeen.length, warnings);
      expect(b.incoming, isNull);
    });
  });

  group('cancelOutgoing before the acceptance (RF-153, RF-156)', () {
    test('while waiting it ends at once and withdraws the warning', () async {
      final (a, b) = await pairOfStacks(senderAtReceiver: PeerRelation.foreign);
      final path = await a.sourceFile('informe.pdf', bytesOf(1536));
      expect(await a.send(b, path), SendStart.started);
      await a.phase(OutgoingPhase.waiting);
      await eventually(() => b.incoming?.stage == IncomingStage.warning);
      a.coordinator.cancelOutgoing();
      expect(a.outgoing, isNull);
      expect(a.coordinator.sending, isFalse);
      expect(a.lastSent!.outcome, TransferOutcome.cancelledHere);
      await eventually(
        () => b.events.whereType<PeerCancelledTransfer>().isNotEmpty,
      );
      final notice = b.events.whereType<PeerCancelledTransfer>().single;
      expect(notice.peerFingerprint, a.fingerprint);
      expect(notice.peerName, 'Laptop');
      expect(b.incoming, isNull);
      expect(b.lastReceived, isNull);
      final offer = b.bodiesOn(ApiPaths.transferOffer).single;
      expect(b.bodiesOn(ApiPaths.transferCancel).single, {
        'transfer': offer['transfer'],
        'reason': 'cancelled',
      });
      expect(a.outgoingSeen.where((v) => v.cancelling), isEmpty);
    });

    test('while requesting it ends at once and sends the cancel', () async {
      final (a, b) = await pairOfStacks();
      final offerGate = heldGate<void>(null);
      b.wrappers[ApiPaths.transferOffer] = (call, inner) async {
        await offerGate.future;
        return inner(call);
      };
      final path = await a.sourceFile('informe.pdf', bytesOf(1536));
      expect(await a.send(b, path), SendStart.started);
      await a.phase(OutgoingPhase.requesting);
      await eventually(() => b.offersReceived == 1);
      a.coordinator.cancelOutgoing();
      expect(a.outgoing, isNull);
      final result = a.lastSent!;
      expect(result.outcome, TransferOutcome.cancelledHere);
      await eventually(() => b.handledOn(ApiPaths.transferCancel) == 1);
      expect(b.bodiesOn(ApiPaths.transferCancel).single['reason'], 'cancelled');
      offerGate.complete();
      await settle(const Duration(milliseconds: 400));
      expect(identical(a.lastSent, result), isTrue);
      expect(b.incoming, isNull);
      expect(b.lastReceived, isNull);
    });

    test('cancelling with nothing in progress does nothing', () async {
      final (a, _) = await pairOfStacks();
      a.coordinator.cancelOutgoing();
      expect(a.lastSent, isNull);
      expect(a.outgoing, isNull);
    });
  });

  group('close of the sending side (punto 63)', () {
    test('closing while waiting cancels and the receiver withdraws', () async {
      final (a, b) = await pairOfStacks(senderAtReceiver: PeerRelation.foreign);
      final path = await a.sourceFile('informe.pdf', bytesOf(1536));
      expect(await a.send(b, path), SendStart.started);
      await a.phase(OutgoingPhase.waiting);
      await eventually(() => b.incoming?.stage == IncomingStage.warning);
      final stopwatch = Stopwatch()..start();
      await a.coordinator.close();
      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 2500)));
      expect(a.lastSent!.outcome, TransferOutcome.cancelledHere);
      expect(b.handledOn(ApiPaths.transferCancel), 1);
      await eventually(
        () => b.events.whereType<PeerCancelledTransfer>().isNotEmpty,
      );
      expect(b.incoming, isNull);
      expect(b.lastReceived, isNull);
    });

    test('E170 RF-186 closing during the upload cancels first, the receiver '
        'ends it as cancelled by the peer and keeps no temporary', () async {
      final writes = WriteThrottle()..hold();
      final (a, b) = await pairOfStacks(receiverWrites: writes.call);
      final path = await a.sourceFile('informe.pdf', bytesOf(8 * 1024 * 1024));
      expect(await a.send(b, path), SendStart.started);
      await eventually(() => writes.calls >= 1, reason: 'upload started');
      expect(a.outgoing!.phase, OutgoingPhase.uploading);
      final stopwatch = Stopwatch()..start();
      await a.coordinator.close();
      expect(stopwatch.elapsed, lessThan(Limits.transferCloseBudget));
      expect(a.lastSent!.outcome, TransferOutcome.cancelledHere);
      expect(b.handledOn(ApiPaths.transferCancel), 1);
      expect(b.bodiesOn(ApiPaths.transferCancel).single['reason'], 'cancelled');
      writes.open();
      expect(
        (await b.receivedResult()).outcome,
        TransferOutcome.cancelledByPeer,
      );
      expect(b.incoming, isNull);
      await eventually(
        () => !Directory(b.tempSub).existsSync(),
        reason: 'temporary removed',
      );
      expect(Directory(b.receiveDir).listSync(), isEmpty);
    });

    test('closing does not wait for a cancel that never ends', () async {
      final (a, face, target) = await stackAndFace();
      face.handlers[ApiPaths.transferCancel] = (_) => face.hold();
      final path = await a.sourceFile('informe.pdf', bytesOf(1024));
      expect(await a.sendTo(target, path), SendStart.started);
      await a.phase(OutgoingPhase.waiting);
      final stopwatch = Stopwatch()..start();
      await a.coordinator.close();
      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 2500)));
      expect(face.count(ApiPaths.transferCancel), 1);
      expect(a.lastSent!.outcome, TransferOutcome.cancelledHere);
    });
  });
}
