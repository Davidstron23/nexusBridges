@TestOn('windows')
library;

import 'dart:io';

import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/transfer/transfer.dart';
import 'package:test/test.dart';

import 'transfer_stacks_harness.dart';
import 'sender_upload_support.dart';

void main() {
  group('E114 E116 RF-224 RF-180 checking until the receiver answers', () {
    test('with the finish held on the receiver the sender stays checking, '
        'renewed by its waits, and ends saved with the answer', () async {
      final (a, b) = await stacks();
      final mark = MarkHold(b);
      final data = randomBytes(256 * kib, 114);
      await sendData(a, b, 'informe.bin', data);
      await mark.reached.future;
      await a.phase(OutgoingPhase.verifying);
      final view = a.outgoing!;
      expect(view.sentBytes, 256 * kib);
      expect(view.size, 256 * kib);
      expect(view.cancelling, isFalse);
      expect(b.incoming!.stage, IncomingStage.verifying);
      final waits = b.handledOn(ApiPaths.transferWait);
      await settle(const Duration(milliseconds: 2500));
      expect(a.outgoing!.phase, OutgoingPhase.verifying);
      expect(a.lastSent, isNull);
      expect(
        b.handledOn(ApiPaths.transferWait) - waits,
        greaterThanOrEqualTo(2),
      );
      mark.open();
      expect((await a.sentResult()).outcome, TransferOutcome.saved);
      expect((await b.receivedResult()).outcome, TransferOutcome.saved);
      expect(
        File('${b.receiveDir}\\informe.bin').readAsBytesSync(),
        orderedEquals(data),
      );
    });
  });

  group('E115 RF-225 without confirmation', () {
    test('a receiver that reads everything and never answers ends as '
        'unconfirmed 30 s after the last byte, and not before', () async {
      final (a, face, target) = await faceTarget();
      face.onUpload = (request, upload) async {
        await upload.readAll(request);
        return face.hold();
      };
      final path = await a.sourceFile('informe.bin', randomBytes(64 * kib, 1));
      expect(await a.sendTo(target, path), SendStart.started);
      await a.phase(OutgoingPhase.verifying);
      await eventually(() => face.uploads.single.complete);
      a.clock.advance(const Duration(milliseconds: 29900));
      await face.moreWaits(1);
      await settle();
      expect(a.outgoing!.phase, OutgoingPhase.verifying);
      expect(a.lastSent, isNull);
      a.clock.advance(const Duration(milliseconds: 100));
      final result = await a.sentResult();
      expect(result.outcome, TransferOutcome.unconfirmed);
      expect(result.outcome.kind, TransferResultKind.unconfirmed);
      expect(face.uploads.single.received.length, 64 * kib);
    });
  });

  group('E168 RF-179 RF-225 a slow drive while saving', () {
    test('a move that takes 45 s keeps the sender checking, renewed by each '
        'wait that says saving, and it ends saved', () async {
      final (a, b) = await stacks();
      final move = Gate<void>(null);
      b.platform.move = (from, folder, name) async {
        await move.wait();
        return realFs.moveToFreeName(from, folder, name);
      };
      await sendData(a, b, 'informe.bin', randomBytes(128 * kib, 168));
      await move.reached.future;
      await a.phase(OutgoingPhase.verifying);
      await advanceDuringWaits(a, b, [
        for (final step in const [10, 10, 10, 10, 5]) Duration(seconds: step),
      ]);
      expect(a.outgoing?.phase, OutgoingPhase.verifying);
      expect(a.lastSent, isNull);
      move.open(null);
      expect((await a.sentResult()).outcome, TransferOutcome.saved);
      expect((await b.receivedResult()).outcome, TransferOutcome.saved);
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('a move that takes 11 min ends as unconfirmed at the 10 min cap even '
        'with renewals, and the receiver still saves it', () async {
      final (a, b) = await stacks(senderConfirm: const Duration(minutes: 5));
      final move = Gate<void>(null);
      b.platform.move = (from, folder, name) async {
        await move.wait();
        return realFs.moveToFreeName(from, folder, name);
      };
      await sendData(a, b, 'informe.bin', randomBytes(128 * kib, 169));
      await move.reached.future;
      await a.phase(OutgoingPhase.verifying);
      await advanceDuringWaits(a, b, const [
        Duration(minutes: 4),
        Duration(minutes: 4),
        Duration(minutes: 1, seconds: 59, milliseconds: 900),
      ]);
      expect(a.outgoing?.phase, OutgoingPhase.verifying);
      expect(a.lastSent, isNull);
      a.clock.advance(const Duration(milliseconds: 100));
      expect((await a.sentResult()).outcome, TransferOutcome.unconfirmed);
      move.open(null);
      expect((await b.receivedResult()).outcome, TransferOutcome.saved);
    }, timeout: const Timeout(Duration(seconds: 60)));
  });
}
