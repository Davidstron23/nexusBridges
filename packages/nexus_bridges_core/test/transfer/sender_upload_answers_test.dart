@TestOn('windows')
library;

import 'dart:async';

import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/transfer/transfer.dart';
import 'package:test/test.dart';

import 'transfer_stacks_harness.dart';
import 'sender_upload_support.dart';

void main() {
  group('A19 answers to the upload', () {
    test('each answer to the upload gives its outcome, asking with wait when '
        'it says nothing', () async {
      final (a, face, target) = await faceTarget();
      final cases = <(String, FaceAnswer, FaceAnswer, TransferOutcome)>[
        (
          '403 and nothing to ask',
          (403, {'error': 'forbidden'}),
          notFound,
          TransferOutcome.uploadNotStarted,
        ),
        (
          '403 and the wait says saved',
          (403, {'error': 'forbidden'}),
          savedAnswer,
          TransferOutcome.saved,
        ),
        (
          '200 without a result',
          (200, {'state': 'uploading'}),
          notFound,
          TransferOutcome.uploadNotStarted,
        ),
        (
          '200 with an unknown body',
          (200, {'what': 1}),
          notFound,
          TransferOutcome.uploadNotStarted,
        ),
        (
          '500',
          (500, {'error': 'internal'}),
          notFound,
          TransferOutcome.uploadNotStarted,
        ),
        (
          'damaged',
          (200, {'state': 'failed', 'reason': 'damaged'}),
          notFound,
          TransferOutcome.damaged,
        ),
        (
          'move failed',
          (200, {'state': 'failed', 'reason': 'move_failed'}),
          notFound,
          TransferOutcome.moveFailed,
        ),
        (
          'saved without the mark',
          (200, {'state': 'saved', 'marked': false}),
          notFound,
          TransferOutcome.savedWithoutMark,
        ),
        (
          'cancelled by the receiver',
          (200, {'state': 'cancelled'}),
          notFound,
          TransferOutcome.cancelledByPeer,
        ),
      ];
      final path = await a.sourceFile('informe.bin', randomBytes(32 * kib, 5));
      TransferResultView? previous;
      for (final (label, uploadAnswer, waitAnswer, outcome) in cases) {
        face.onUpload = (request, upload) async {
          await upload.readAll(request);
          return uploadAnswer;
        };
        face.handlers[ApiPaths.transferWait] = (_) => waitAnswer;
        expect(await a.sendTo(target, path), SendStart.started);
        final result = await a.sentResult(after: previous);
        expect(result.outcome, outcome, reason: label);
        previous = result;
      }
      expect(face.uploads, hasLength(cases.length));
    });

    test('a final state in a renewal wait does not end the send; the answer '
        'of the upload does', () async {
      final (a, face, target) = await faceTarget();
      face.handlers[ApiPaths.transferWait] = (_) =>
          (200, {'state': 'failed', 'reason': 'damaged'});
      face.onUpload = (request, upload) async {
        await upload.readAll(request);
        await face.moreWaits(2);
        return savedAnswer;
      };
      final path = await a.sourceFile('informe.bin', randomBytes(32 * kib, 6));
      expect(await a.sendTo(target, path), SendStart.started);
      expect((await a.sentResult()).outcome, TransferOutcome.saved);
      expect(face.count(ApiPaths.transferWait), greaterThanOrEqualTo(2));
    });

    test('a receiver that stops listening after accepting ends as upload not '
        'started', () async {
      final (a, face, target) = await faceTarget();
      face.handlers[ApiPaths.transferOffer] = (_) {
        unawaited(face.server.close());
        return (200, {'state': 'accepted', 'permit': randomHex(16)});
      };
      final path = await a.sourceFile('informe.bin', randomBytes(32 * kib, 7));
      expect(await a.sendTo(target, path), SendStart.started);
      expect((await a.sentResult()).outcome, TransferOutcome.uploadNotStarted);
      expect(face.uploads, isEmpty);
    });

    test('an upload that stalls asks and ends as idle', () async {
      final (a, face, target) = await faceTarget(
        idleTimeout: const Duration(seconds: 1),
      );
      face.handlers[ApiPaths.transferWait] = (_) => notFound;
      face.onUpload = (request, upload) async {
        await upload.readSome(request);
        return face.hold();
      };
      final path = await a.sourceFile('informe.bin', randomBytes(16 * mib, 8));
      expect(await a.sendTo(target, path), SendStart.started);
      final result = await a.sentResult(limit: const Duration(seconds: 15));
      expect(result.outcome, TransferOutcome.idle);
      expect(face.uploads.single.complete, isFalse);
    });
  });
}
