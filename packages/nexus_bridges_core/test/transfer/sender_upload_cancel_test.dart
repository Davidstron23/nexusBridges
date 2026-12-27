@TestOn('windows')
library;

import 'dart:io';

import 'package:nexus_bridges_core/src/pairing/pairing.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/transfer/transfer.dart';
import 'package:test/test.dart';

import 'transfer_stacks_harness.dart';
import 'sender_upload_support.dart';

void main() {
  group('E94 E119 RF-164 RF-183 cancelling an accepted send', () {
    test('during the upload: cancelling is false until asked, then true, '
        'the sender ends cancelled here and the receiver keeps '
        'nothing', () async {
      final writes = WriteThrottle()..hold();
      final (a, b) = await stacks(receiverWrites: writes.call);
      await sendData(a, b, 'informe.bin', randomBytes(8 * mib, 94));
      await eventually(() => writes.calls >= 1, reason: 'upload started');
      expect(a.outgoing!.phase, OutgoingPhase.uploading);
      expect(a.outgoingSeen.where((v) => v.cancelling), isEmpty);
      a.coordinator.cancelOutgoing();
      expect(a.outgoing!.cancelling, isTrue);
      expect(a.lastSent, isNull);
      final result = await a.sentResult();
      expect(result.outcome, TransferOutcome.cancelledHere);
      expect(result.outcome.kind, TransferResultKind.cancelled);
      expect(b.bodiesOn(ApiPaths.transferCancel).single['reason'], 'cancelled');
      writes.open();
      expect(
        (await b.receivedResult()).outcome,
        TransferOutcome.cancelledByPeer,
      );
      await nothingLeft(b);
      expect(namesIn(b.receiveDir), isEmpty);
      final seen = a.outgoingSeen;
      final first = seen.indexWhere((v) => v.cancelling);
      expect(first, greaterThan(0));
      expect(
        seen.skip(first),
        everyElement(predicate<OutgoingTransferView>((v) => v.cancelling)),
      );
    });

    test('while checking with the finish held: the cancel waits for the end, '
        'answers saved and the sender shows saved', () async {
      final (a, b) = await stacks();
      final mark = MarkHold(b);
      final data = randomBytes(256 * kib, 95);
      await sendData(a, b, 'informe.bin', data);
      await mark.reached.future;
      await a.phase(OutgoingPhase.verifying);
      a.coordinator.cancelOutgoing();
      expect(a.outgoing!.cancelling, isTrue);
      expect(a.outgoing!.phase, OutgoingPhase.verifying);
      await eventually(() => b.handledOn(ApiPaths.transferCancel) == 1);
      await settle(const Duration(milliseconds: 300));
      expect(a.lastSent, isNull);
      mark.open();
      expect((await a.sentResult()).outcome, TransferOutcome.saved);
      expect((await b.receivedResult()).outcome, TransferOutcome.saved);
      expect(
        File('${b.receiveDir}\\informe.bin').readAsBytesSync(),
        orderedEquals(data),
      );
    });

    test('a cancel that is never answered is waited 2 s and then the upload '
        'is cut', () async {
      final (a, face, target) = await faceTarget();
      face.onUpload = (request, upload) async {
        await upload.readSome(request);
        return face.hold();
      };
      face.handlers[ApiPaths.transferCancel] = (_) => face.hold();
      final path = await a.sourceFile('informe.bin', randomBytes(8 * mib, 96));
      expect(await a.sendTo(target, path), SendStart.started);
      await eventually(() => face.uploads.isNotEmpty);
      expect(a.outgoing!.phase, OutgoingPhase.uploading);
      final stopwatch = Stopwatch()..start();
      a.coordinator.cancelOutgoing();
      expect(a.outgoing!.cancelling, isTrue);
      a.coordinator.cancelOutgoing();
      final result = await a.sentResult();
      expect(result.outcome, TransferOutcome.cancelledHere);
      expect(
        stopwatch.elapsed,
        greaterThan(const Duration(milliseconds: 1800)),
      );
      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 3500)));
      expect(face.count(ApiPaths.transferCancel), 1);
    });
  });

  group('E96 RF-188 the interface of the sender goes down', () {
    test('while the warning is open: interface down at once and the '
        'receiver withdraws the warning', () async {
      final (a, b) = await stacks(senderAtReceiver: PeerRelation.foreign);
      await sendData(a, b, 'informe.bin', randomBytes(32 * kib, 961));
      await a.phase(OutgoingPhase.waiting);
      await eventually(() => b.incoming?.stage == IncomingStage.warning);
      a.coordinator.interfacesChanged({'other#10.0.0.1'});
      expect(a.outgoing, isNull);
      expect(a.lastSent!.outcome, TransferOutcome.interfaceDown);
      expect(a.lastSent!.outcome.kind, TransferResultKind.failed);
      await eventually(
        () => b.events.whereType<PeerCancelledTransfer>().isNotEmpty,
      );
      expect(b.incoming, isNull);
      expect(b.lastReceived, isNull);
    });

    test('accepted, before the receiver reads the upload: interface down '
        'and the receiver ends it without a temporary', () async {
      final (a, b) = await stacks();
      final held = Gate<void>(null);
      b.uploadWrapper = (upload, inner) async {
        await held.wait();
        return inner(upload);
      };
      await sendData(a, b, 'informe.bin', randomBytes(32 * kib, 962));
      await held.reached.future;
      expect(a.outgoing!.phase, OutgoingPhase.uploading);
      a.coordinator.interfacesChanged(const {});
      expect(a.lastSent!.outcome, TransferOutcome.interfaceDown);
      await eventually(() => b.handledOn(ApiPaths.transferCancel) == 1);
      expect(
        (await b.receivedResult()).outcome,
        TransferOutcome.cancelledByPeer,
      );
      held.open(null);
      await nothingLeft(b);
      expect(namesIn(b.receiveDir), isEmpty);
    });

    test('during the upload: interface down and the receiver keeps '
        'nothing', () async {
      final writes = WriteThrottle()..hold();
      final (a, b) = await stacks(receiverWrites: writes.call);
      await sendData(a, b, 'informe.bin', randomBytes(8 * mib, 963));
      await eventually(() => writes.calls >= 1, reason: 'upload started');
      a.coordinator.interfacesChanged({a.iface.id, 'other#10.0.0.1'});
      await settle();
      expect(a.outgoing!.phase, OutgoingPhase.uploading);
      a.coordinator.interfacesChanged({'other#10.0.0.1'});
      expect(a.outgoing, isNull);
      expect(a.lastSent!.outcome, TransferOutcome.interfaceDown);
      writes.open();
      expect(
        (await b.receivedResult()).outcome,
        TransferOutcome.cancelledByPeer,
      );
      await nothingLeft(b);
      expect(namesIn(b.receiveDir), isEmpty);
    });
  });

  group('E98 RF-190 the relation changes after accepting', () {
    test('from mine to foreign while uploading: the send ends saved', () async {
      final writes = WriteThrottle()..hold();
      final (a, b) = await stacks(receiverWrites: writes.call);
      final data = randomBytes(2 * mib, 98);
      await sendData(a, b, 'informe.bin', data);
      await eventually(() => writes.calls >= 1, reason: 'upload started');
      await b.trust(a.identity, name: 'Laptop', relation: PeerRelation.foreign);
      b.coordinator.pairedChanged();
      writes.open();
      expect((await a.sentResult()).outcome, TransferOutcome.saved);
      expect((await b.receivedResult()).outcome, TransferOutcome.saved);
      expect(
        File('${b.receiveDir}\\informe.bin').readAsBytesSync(),
        orderedEquals(data),
      );
    });

    test('from foreign to mine after accepting the warning: the send ends '
        'saved', () async {
      final writes = WriteThrottle()..hold();
      final (a, b) = await stacks(
        senderAtReceiver: PeerRelation.foreign,
        receiverWrites: writes.call,
      );
      await sendData(a, b, 'informe.bin', randomBytes(2 * mib, 99));
      await eventually(() => b.incoming?.stage == IncomingStage.warning);
      b.coordinator.answerWarning(b.incoming!.sessionId, accept: true);
      await eventually(() => writes.calls >= 1, reason: 'upload started');
      await b.trust(a.identity, name: 'Laptop');
      b.coordinator.pairedChanged();
      writes.open();
      expect((await a.sentResult()).outcome, TransferOutcome.saved);
      expect((await b.receivedResult()).outcome, TransferOutcome.saved);
    });
  });

  group('E170 RF-186 RF-189 the sender closes or unpairs', () {
    test('closing while preparing: the receiver sees nothing', () async {
      final (a, b) = await stacks();
      final typeCheck = Gate<bool>(false);
      a.platform.dangerous = (_) => typeCheck.wait();
      await sendData(a, b, 'x.chm', randomBytes(32 * kib, 170));
      await typeCheck.reached.future;
      expect(a.outgoing!.phase, OutgoingPhase.preparing);
      await a.coordinator.close();
      expect(a.lastSent!.outcome, TransferOutcome.cancelledHere);
      await settle(const Duration(milliseconds: 300));
      expect(b.handledTotal, 0);
      expect(b.incomingSeen, isEmpty);
      expect(b.lastReceived, isNull);
    });

    test('closing while checking with the finish held ends within the budget '
        'and the receiver still saves the file', () async {
      final (a, b) = await stacks();
      final mark = MarkHold(b);
      await sendData(a, b, 'informe.bin', randomBytes(256 * kib, 171));
      await mark.reached.future;
      await a.phase(OutgoingPhase.verifying);
      final stopwatch = Stopwatch()..start();
      await a.coordinator.close();
      expect(stopwatch.elapsed, lessThan(Limits.transferCloseBudget));
      expect(a.lastSent!.outcome, TransferOutcome.cancelledHere);
      expect(b.handledOn(ApiPaths.transferCancel), 1);
      mark.open();
      expect((await b.receivedResult()).outcome, TransferOutcome.saved);
    });

    test('peerUnpaired while uploading ends as unpaired, sends the cancel '
        'and the receiver keeps nothing', () async {
      final writes = WriteThrottle()..hold();
      final (a, b) = await stacks(receiverWrites: writes.call);
      await sendData(a, b, 'informe.bin', randomBytes(4 * mib, 172));
      await eventually(() => writes.calls >= 1, reason: 'upload started');
      final stopwatch = Stopwatch()..start();
      await a.coordinator.peerUnpaired(b.fingerprint);
      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 2500)));
      expect(a.outgoing, isNull);
      expect(a.lastSent!.outcome, TransferOutcome.unpaired);
      expect(a.lastSent!.outcome.kind, TransferResultKind.cancelled);
      await eventually(() => b.handledOn(ApiPaths.transferCancel) == 1);
      expect(b.bodiesOn(ApiPaths.transferCancel).single['reason'], 'cancelled');
      writes.open();
      final received = await b.receivedResult();
      expect(received.outcome, isNot(TransferOutcome.saved));
      expect(received.outcome.kind, isNot(TransferResultKind.saved));
      await nothingLeft(b);
      expect(namesIn(b.receiveDir), isEmpty);
    });

    test('peerUnpaired while waiting returns once the cancel is delivered '
        'and the receiver withdraws the warning', () async {
      final (a, b) = await stacks(senderAtReceiver: PeerRelation.foreign);
      await sendData(a, b, 'informe.bin', randomBytes(32 * kib, 173));
      await a.phase(OutgoingPhase.waiting);
      await eventually(() => b.incoming?.stage == IncomingStage.warning);
      await a.coordinator.peerUnpaired(b.fingerprint);
      expect(b.handledOn(ApiPaths.transferCancel), 1);
      expect(a.lastSent!.outcome, TransferOutcome.unpaired);
      await eventually(
        () => b.events.whereType<PeerCancelledTransfer>().isNotEmpty,
      );
      expect(b.incoming, isNull);
    });

    test('peerUnpaired of another device changes nothing', () async {
      final writes = WriteThrottle()..hold();
      final (a, b) = await stacks(receiverWrites: writes.call);
      await sendData(a, b, 'informe.bin', randomBytes(mib, 174));
      await eventually(() => writes.calls >= 1, reason: 'upload started');
      await a.coordinator.peerUnpaired(a.fingerprint);
      expect(a.outgoing, isNotNull);
      expect(a.lastSent, isNull);
      expect(b.handledOn(ApiPaths.transferCancel), 0);
      writes.open();
      expect((await a.sentResult()).outcome, TransferOutcome.saved);
    });

    test('pairedChanged without the receiver ends as unpaired at once and the '
        'receiver keeps nothing', () async {
      final writes = WriteThrottle()..hold();
      final (a, b) = await stacks(receiverWrites: writes.call);
      await sendData(a, b, 'informe.bin', randomBytes(8 * mib, 175));
      await eventually(() => writes.calls >= 1, reason: 'upload started');
      a.coordinator.pairedChanged();
      expect(a.outgoing!.phase, OutgoingPhase.uploading);
      await a.paired.remove(b.fingerprint);
      a.coordinator.pairedChanged();
      expect(a.outgoing, isNull);
      expect(a.lastSent!.outcome, TransferOutcome.unpaired);
      writes.open();
      expect(
        (await b.receivedResult()).outcome,
        TransferOutcome.cancelledByPeer,
      );
      await nothingLeft(b);
    });

    test('the receiver unpairing the sender while uploading: the sender '
        'sees the cut and ends as connection lost', () async {
      final writes = WriteThrottle()..hold();
      final (a, b) = await stacks(receiverWrites: writes.call);
      await sendData(a, b, 'informe.bin', randomBytes(4 * mib, 176));
      await eventually(() => writes.calls >= 1, reason: 'upload started');
      await b.forget(a.fingerprint);
      await b.coordinator.peerUnpaired(a.fingerprint);
      writes.open();
      expect((await b.receivedResult()).outcome, TransferOutcome.unpaired);
      await nothingLeft(b);
      await settle(const Duration(milliseconds: 500));
      expect(a.lastSent, isNull);
      a.clock.advance(Limits.transferConfirmTimeout);
      final result = await a.sentResult();
      expect(result.outcome, TransferOutcome.connectionLost);
    });
  });

  group('A24 closing the sending side', () {
    test('closing while uploading to a receiver that never answers the cancel '
        'ends within 2.5 s', () async {
      final (a, face, target) = await faceTarget();
      face.onUpload = (request, upload) async {
        await upload.readSome(request);
        return face.hold();
      };
      face.handlers[ApiPaths.transferCancel] = (_) => face.hold();
      final path = await a.sourceFile('informe.bin', randomBytes(8 * mib, 24));
      expect(await a.sendTo(target, path), SendStart.started);
      await eventually(() => face.uploads.isNotEmpty);
      final stopwatch = Stopwatch()..start();
      await a.coordinator.close();
      expect(stopwatch.elapsed, lessThan(const Duration(milliseconds: 2500)));
      expect(a.lastSent!.outcome, TransferOutcome.cancelledHere);
      expect(face.count(ApiPaths.transferCancel), 1);
    });
  });
}
