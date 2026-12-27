import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/transfer/transfer.dart';
import 'package:test/test.dart';

import 'transfer_stacks_harness.dart';
import 'sender_support.dart';

void main() {
  group('offer answers (A19 and punto 63)', () {
    test('each answer to the offer gives its outcome', () async {
      final (a, face, target) = await stackAndFace();
      final path = await a.sourceFile('informe.pdf', bytesOf(1024));
      final grant = randomHex(16);
      final cases = <(FaceAnswer, TransferOutcome)>[
        ((409, {'error': 'busy'}), TransferOutcome.busy),
        ((429, {'error': 'rate_limited'}), TransferOutcome.busy),
        ((503, {'error': 'unavailable'}), TransferOutcome.busy),
        ((403, {'error': 'declined'}), TransferOutcome.declined),
        ((403, {'error': 'forbidden'}), TransferOutcome.noContact),
        ((400, {'error': 'incompatible'}), TransferOutcome.incompatible),
        ((413, {'error': 'too_large'}), TransferOutcome.tooLargeForPeer),
        ((413, <String, Object?>{}), TransferOutcome.incompatible),
        ((422, {'error': 'invalid_name'}), TransferOutcome.invalidName),
        ((422, {'error': 'path_too_long'}), TransferOutcome.pathTooLong),
        ((415, {'error': 'blocked_type'}), TransferOutcome.blockedType),
        ((507, {'error': 'no_space'}), TransferOutcome.noSpace),
        ((500, {'error': 'internal'}), TransferOutcome.noContact),
        ((404, {'error': 'not_found'}), TransferOutcome.noContact),
        (
          (200, {'state': 'waiting', 'picker': false}),
          TransferOutcome.noContact,
        ),
        (
          (202, {'state': 'accepted', 'permit': grant}),
          TransferOutcome.noContact,
        ),
        ((200, {'state': 'accepted'}), TransferOutcome.noContact),
        ((202, {'state': 'waiting'}), TransferOutcome.noContact),
        (
          (200, {'state': 'rejected', 'reason': 'declined'}),
          TransferOutcome.noContact,
        ),
      ];
      TransferResultView? previous;
      for (final (answer, outcome) in cases) {
        face.handlers[ApiPaths.transferOffer] = (_) => answer;
        expect(await a.sendTo(target, path), SendStart.started);
        final result = await a.sentResult(after: previous);
        expect(result.outcome, outcome, reason: '${answer.$1} ${answer.$2}');
        expect(result.rateLimited, answer.$1 == 429);
        previous = result;
      }
      expect(face.count(ApiPaths.transferOffer), cases.length);
      expect(face.count(ApiPaths.transferWait), 0);
      expect(face.count(ApiPaths.transferCancel), 0);
      expect(a.logs.join('\n'), isNot(contains(grant)));
    });

    test('an immediate acceptance uploads at once with the permit and ends '
        'with the answer of the upload', () async {
      final (a, face, target) = await stackAndFace();
      final grant = randomHex(16);
      face.handlers[ApiPaths.transferOffer] = (_) =>
          (200, {'state': 'accepted', 'permit': grant});
      final data = bytesOf(1024);
      final path = await a.sourceFile('informe.pdf', data);
      expect(await a.sendTo(target, path), SendStart.started);
      final result = await a.sentResult();
      expect(result.outcome, TransferOutcome.saved);
      expect(a.phasesSeen, contains(OutgoingPhase.uploading));
      expect(face.calls.take(2).map((c) => c.path), [
        ApiPaths.transferOffer,
        ApiPaths.transferUpload,
      ]);
      final offer = face.bodiesOn(ApiPaths.transferOffer).single;
      final upload = face.uploads.single;
      expect(upload.transfer, offer['transfer']);
      expect(upload.permit, grant);
      expect(upload.contentLength, 1024);
      expect(upload.received.toBytes(), data);
      expect(a.logs.join('\n'), isNot(contains(grant)));
    });
  });

  group('wait answers (A19 and punto 63)', () {
    test('each answer to the wait gives its outcome', () async {
      final (a, face, target) = await stackAndFace();
      final path = await a.sourceFile('informe.pdf', bytesOf(1024));
      final cases = <(FaceAnswer, TransferOutcome)>[
        (
          (200, {'state': 'rejected', 'reason': 'declined'}),
          TransferOutcome.declined,
        ),
        (
          (200, {'state': 'rejected', 'reason': 'unanswered'}),
          TransferOutcome.unanswered,
        ),
        (
          (200, {'state': 'rejected', 'reason': 'no_folder'}),
          TransferOutcome.noFolder,
        ),
        (
          (200, {'state': 'rejected', 'reason': 'no_space'}),
          TransferOutcome.noSpace,
        ),
        (
          (200, {'state': 'rejected', 'reason': 'path_too_long'}),
          TransferOutcome.pathTooLong,
        ),
        ((200, {'state': 'cancelled'}), TransferOutcome.cancelledByPeer),
        ((404, {'error': 'not_found'}), TransferOutcome.noContact),
        ((401, {'error': 'unauthorized'}), TransferOutcome.noContact),
        ((500, {'error': 'internal'}), TransferOutcome.noContact),
        ((200, {'state': 'uploading'}), TransferOutcome.noContact),
        ((200, {'state': 'waiting'}), TransferOutcome.noContact),
        ((200, {'state': 'accepted'}), TransferOutcome.noContact),
        (
          (200, {'state': 'rejected', 'reason': 'whatever'}),
          TransferOutcome.noContact,
        ),
      ];
      TransferResultView? previous;
      for (final (answer, outcome) in cases) {
        face.handlers[ApiPaths.transferWait] = (_) => answer;
        expect(await a.sendTo(target, path), SendStart.started);
        final result = await a.sentResult(after: previous);
        expect(result.outcome, outcome, reason: '${answer.$1} ${answer.$2}');
        expect(result.rateLimited, answer.$1 == 429);
        previous = result;
      }
    });

    test('a 429 and a lost wait reply are retried after a second', () async {
      final (a, face, target) = await stackAndFace();
      final grant = randomHex(16);
      final stamps = <Duration>[];
      final stopwatch = Stopwatch()..start();
      face.handlers[ApiPaths.transferWait] = (_) {
        stamps.add(stopwatch.elapsed);
        return switch (stamps.length) {
          1 => (429, {'error': 'rate_limited'}),
          2 => null,
          _ => (200, {'state': 'accepted', 'permit': grant}),
        };
      };
      var uploadAt = Duration.zero;
      face.onUpload = (request, upload) async {
        uploadAt = stopwatch.elapsed;
        await upload.readAll(request);
        return savedAnswer;
      };
      final path = await a.sourceFile('informe.pdf', bytesOf(1024));
      expect(await a.sendTo(target, path), SendStart.started);
      final result = await a.sentResult(limit: const Duration(seconds: 10));
      expect(result.outcome, TransferOutcome.saved);
      expect(stamps.length, greaterThanOrEqualTo(3));
      expect(
        stamps[1] - stamps[0],
        greaterThan(const Duration(milliseconds: 900)),
      );
      expect(
        stamps[2] - stamps[1],
        greaterThan(const Duration(milliseconds: 900)),
      );
      expect(uploadAt, greaterThanOrEqualTo(stamps[2]));
      expect(face.uploads.single.permit, grant);
      expect(a.logs.join('\n'), isNot(contains(grant)));
    });

    test('every wait carries the transfer of the offer', () async {
      final (a, face, target) = await stackAndFace();
      face.handlers[ApiPaths.transferWait] = (_) {
        a.clock.advance(const Duration(seconds: 1));
        return (200, {'state': 'waiting', 'picker': false});
      };
      final path = await a.sourceFile('informe.pdf', bytesOf(1024));
      expect(await a.sendTo(target, path), SendStart.started);
      await a.phase(OutgoingPhase.waiting);
      await face.moreWaits(3);
      final offer = face.bodiesOn(ApiPaths.transferOffer).single;
      for (final wait in face.bodiesOn(ApiPaths.transferWait)) {
        expect(wait, {'transfer': offer['transfer']});
      }
    });
  });

  group('E112 RF-219 150 s without a decision', () {
    test('a receiver that always waits ends as unanswered at 150 s', () async {
      final (a, face, target) = await stackAndFace();
      final path = await a.sourceFile('informe.pdf', bytesOf(1024));
      expect(await a.sendTo(target, path), SendStart.started);
      await a.phase(OutgoingPhase.waiting);
      a.clock.advance(const Duration(milliseconds: 149900));
      await face.moreWaits(2);
      await settle();
      expect(a.outgoing!.phase, OutgoingPhase.waiting);
      expect(a.lastSent, isNull);
      expect(face.count(ApiPaths.transferCancel), 0);
      a.clock.advance(const Duration(milliseconds: 100));
      final result = await a.sentResult();
      expect(result.outcome, TransferOutcome.unanswered);
      await eventually(() => face.count(ApiPaths.transferCancel) == 1);
      final offer = face.bodiesOn(ApiPaths.transferOffer).single;
      expect(face.bodiesOn(ApiPaths.transferCancel).single, {
        'transfer': offer['transfer'],
        'reason': 'cancelled',
      });
    });
  });

  group('E176 [SEG] RF-219 the wait with the picker open is bounded', () {
    test(
      'time with the picker open is not counted towards the 150 s',
      () async {
        final (a, face, target) = await stackAndFace();
        final path = await a.sourceFile('informe.pdf', bytesOf(1024));
        expect(await a.sendTo(target, path), SendStart.started);
        await a.phase(OutgoingPhase.waiting);
        a.clock.advance(const Duration(seconds: 100));
        var lastPicker = false;
        face.handlers[ApiPaths.transferWait] = (_) {
          if (lastPicker) a.clock.advance(const Duration(seconds: 1));
          lastPicker = face.picker;
          return (200, {'state': 'waiting', 'picker': face.picker});
        };
        face.picker = true;
        await face.moreWaits(2);
        a.clock.advance(const Duration(seconds: 100));
        await face.moreWaits(2);
        a.clock.advance(const Duration(seconds: 100));
        await face.moreWaits(2);
        expect(a.outgoing!.phase, OutgoingPhase.waiting);
        face.picker = false;
        await face.moreWaits(2);
        a.clock.advance(const Duration(milliseconds: 49900));
        await face.moreWaits(2);
        await settle();
        expect(a.outgoing!.phase, OutgoingPhase.waiting);
        expect(a.lastSent, isNull);
        a.clock.advance(const Duration(milliseconds: 100));
        expect((await a.sentResult()).outcome, TransferOutcome.unanswered);
        await eventually(() => face.count(ApiPaths.transferCancel) == 1);
      },
    );

    test('a receiver that always has the picker open ends at 10 min', () async {
      final (a, face, target) = await stackAndFace();
      face.picker = true;
      final path = await a.sourceFile('informe.pdf', bytesOf(1024));
      expect(await a.sendTo(target, path), SendStart.started);
      await a.phase(OutgoingPhase.waiting);
      for (var i = 0; i < 5; i++) {
        a.clock.advance(const Duration(minutes: 1));
        await face.moreWaits(1);
      }
      a.clock.advance(const Duration(minutes: 4, milliseconds: 59900));
      await face.moreWaits(2);
      await settle();
      expect(a.outgoing!.phase, OutgoingPhase.waiting);
      expect(a.lastSent, isNull);
      a.clock.advance(const Duration(milliseconds: 100));
      expect((await a.sentResult()).outcome, TransferOutcome.unanswered);
      await eventually(() => face.count(ApiPaths.transferCancel) == 1);
      expect(
        face.bodiesOn(ApiPaths.transferCancel).single['reason'],
        'cancelled',
      );
    });

    for (final picker in [false, true]) {
      test(
        'cancelOutgoing ends at once in the middle (picker $picker)',
        () async {
          final (a, face, target) = await stackAndFace();
          face.picker = picker;
          final path = await a.sourceFile('informe.pdf', bytesOf(1024));
          expect(await a.sendTo(target, path), SendStart.started);
          await a.phase(OutgoingPhase.waiting);
          a.clock.advance(const Duration(seconds: 120));
          await face.moreWaits(2);
          expect(a.outgoing!.phase, OutgoingPhase.waiting);
          a.coordinator.cancelOutgoing();
          expect(a.outgoing, isNull);
          expect(a.lastSent!.outcome, TransferOutcome.cancelledHere);
          await eventually(() => face.count(ApiPaths.transferCancel) == 1);
          expect(
            face.bodiesOn(ApiPaths.transferCancel).single['reason'],
            'cancelled',
          );
        },
      );
    }
  });
}
