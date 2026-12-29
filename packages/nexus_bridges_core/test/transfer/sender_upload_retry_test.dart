@TestOn('windows')
library;

import 'dart:async';

import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/transfer/transfer.dart';
import 'package:test/test.dart';

import 'transfer_stacks_harness.dart';
import 'sender_upload_support.dart';

void main() {
  group('E160 RF-179 RF-225 asking after a failure', () {
    test('a cut after the last byte, two 429 and a held saving end as saved '
        'within 30 s, a second after each 429', () async {
      final (a, face, target) = await faceTarget(
        pollHold: Limits.transferPollHold,
      );
      final stopwatch = Stopwatch()..start();
      var cut = false;
      var heldBeforeCut = 0;
      final afterCut = <Duration>[];
      face.onUpload = (request, upload) async {
        await upload.readAll(request);
        await eventually(
          () => heldBeforeCut >= 1,
          reason: 'a renewal held before the cut',
        );
        cut = true;
        return null;
      };
      face.handlers[ApiPaths.transferWait] = (_) async {
        if (!cut) {
          heldBeforeCut++;
          return face.hold();
        }
        afterCut.add(stopwatch.elapsed);
        switch (afterCut.length) {
          case 1 || 2:
            return (429, {'error': 'rate_limited'});
          case 3:
            await Future<void>.delayed(const Duration(seconds: 7));
            return (200, {'state': 'saving'});
          default:
            return savedAnswer;
        }
      };
      final path = await a.sourceFile('informe.bin', randomBytes(256 * kib, 2));
      expect(await a.sendTo(target, path), SendStart.started);
      final result = await a.sentResult(limit: const Duration(seconds: 30));
      expect(result.outcome, TransferOutcome.saved);
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 30)));
      expect(afterCut, hasLength(4));
      expect(
        afterCut[1] - afterCut[0],
        greaterThan(const Duration(milliseconds: 900)),
      );
      expect(
        afterCut[2] - afterCut[1],
        greaterThan(const Duration(milliseconds: 900)),
      );
      expect(
        afterCut[3] - afterCut[2],
        greaterThan(const Duration(seconds: 6)),
      );
    }, timeout: const Timeout(Duration(seconds: 60)));

    test('a cut after the last byte with nobody to ask ends as '
        'unconfirmed', () async {
      final (a, face, target) = await faceTarget();
      face.handlers[ApiPaths.transferWait] = (_) => notFound;
      face.onUpload = (request, upload) async {
        await upload.readAll(request);
        return null;
      };
      final path = await a.sourceFile('informe.bin', randomBytes(64 * kib, 3));
      expect(await a.sendTo(target, path), SendStart.started);
      expect((await a.sentResult()).outcome, TransferOutcome.unconfirmed);
      expect(face.uploads.single.complete, isTrue);
    });

    test('a cut in the middle of the body while the waits keep saying '
        'uploading ends as connection lost 30 s after the cut', () async {
      final (a, face, target) = await faceTarget();
      face.onUpload = (request, upload) async {
        await upload.readSome(request);
        return null;
      };
      face.handlers[ApiPaths.transferWait] = (_) =>
          (200, {'state': 'uploading'});
      final path = await a.sourceFile('informe.bin', randomBytes(8 * mib, 4));
      expect(await a.sendTo(target, path), SendStart.started);
      await eventually(() => face.uploads.isNotEmpty);
      await face.moreWaits(2);
      expect(a.lastSent, isNull);
      expect(a.outgoing!.phase, OutgoingPhase.uploading);
      a.clock.advance(const Duration(milliseconds: 29900));
      await face.moreWaits(1);
      await settle();
      expect(a.lastSent, isNull);
      a.clock.advance(const Duration(milliseconds: 100));
      final result = await a.sentResult();
      expect(result.outcome, TransferOutcome.connectionLost);
      expect(face.uploads.single.complete, isFalse);
    });
  });
}
