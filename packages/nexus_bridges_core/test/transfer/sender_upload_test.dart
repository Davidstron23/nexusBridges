@TestOn('windows')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:nexus_bridges_core/src/pairing/pairing.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/transfer/transfer.dart';
import 'package:test/test.dart';
import 'package:win32/win32.dart';

import 'transfer_stacks_harness.dart';
import 'sender_upload_support.dart';

void main() {
  group('E116 RF-179 RF-180 a complete send', () {
    test('a 3 MiB file is saved with its SHA-256 verified, marked, and the '
        'sender says saved only once the receiver has it', () async {
      final (a, b) = await stacks();
      final data = randomBytes(3 * mib, 116);
      TransferResultView? receiverAtSaved;
      a.coordinator.changes.listen((_) {
        if (a.lastSent != null) receiverAtSaved ??= b.lastReceived;
      });
      await sendData(a, b, 'informe.bin', data);
      final sent = await a.sentResult();
      expect(sent.outcome, TransferOutcome.saved);
      expect(sent.outcome.kind, TransferResultKind.saved);
      expect(sent.direction, TransferDirection.outgoing);
      expect(sent.peerFingerprint, b.fingerprint);
      expect(sent.peerName, 'Sobremesa');
      expect(sent.fileName, 'informe.bin');
      expect(sent.canReveal, isFalse);
      expect(receiverAtSaved?.outcome, TransferOutcome.saved);
      final received = await b.receivedResult();
      expect(received.outcome, TransferOutcome.saved);
      expect(received.direction, TransferDirection.incoming);
      expect(received.peerName, 'Laptop');
      expect(received.canReveal, isTrue);
      final saved = File('${b.receiveDir}\\informe.bin');
      final offer = b.bodiesOn(ApiPaths.transferOffer).single;
      expect(offer['sha256'], digestOf(data));
      expect(digestOf(saved.readAsBytesSync()), offer['sha256']);
      expect(saved.lengthSync(), 3 * mib);
      expect(hasMark(saved.path), isTrue);
      expect(
        a.phasesSeen,
        containsAllInOrder([
          OutgoingPhase.preparing,
          OutgoingPhase.uploading,
          OutgoingPhase.verifying,
        ]),
      );
      for (final view in a.outgoingSeen) {
        if (view.phase == OutgoingPhase.verifying) {
          expect(view.sentBytes, 3 * mib);
        }
      }
      expect(b.handledOn(ApiPaths.transferUpload), 1);
      expect(namesIn(b.receiveDir), ['informe.bin']);
      await nothingLeft(b);
      expect(a.coordinator.busy, isFalse);
      expect(b.coordinator.busy, isFalse);
    });
  });

  group('E118 RF-163 RF-223 progress and empty files', () {
    test('0 bytes: from uploading to verifying with nothing sent, never a '
        'partial amount, and saved on both', () async {
      final (a, b) = await stacks();
      await sendData(a, b, 'vacio.txt', const []);
      expect((await a.sentResult()).outcome, TransferOutcome.saved);
      final upload = [
        for (final view in a.outgoingSeen)
          if (view.phase == OutgoingPhase.uploading ||
              view.phase == OutgoingPhase.verifying)
            view,
      ];
      expect(upload, isNotEmpty);
      for (final view in upload) {
        expect(view.size, 0);
        expect(view.sentBytes, 0);
      }
      expect(
        a.phasesSeen,
        containsAllInOrder([OutgoingPhase.uploading, OutgoingPhase.verifying]),
      );
      expect((await b.receivedResult()).outcome, TransferOutcome.saved);
      final saved = File('${b.receiveDir}\\vacio.txt');
      expect(saved.lengthSync(), 0);
      expect(hasMark(saved.path), isTrue);
      await nothingLeft(b);
    });

    test('1 byte: saved on both with its byte', () async {
      final (a, b) = await stacks();
      await sendData(a, b, 'uno.txt', const [42]);
      expect((await a.sentResult()).outcome, TransferOutcome.saved);
      for (final view in a.outgoingSeen) {
        if (view.phase == OutgoingPhase.verifying) expect(view.sentBytes, 1);
        expect(view.sentBytes, lessThanOrEqualTo(1));
      }
      expect((await b.receivedResult()).outcome, TransferOutcome.saved);
      expect(File('${b.receiveDir}\\uno.txt').readAsBytesSync(), [42]);
    });

    test('8 MiB with a still clock: sentBytes only grows, ends at the size, '
        'and changes come only on the first and the last byte', () async {
      final (a, b) = await stacks(
        receiverWrites: WriteThrottle(delay: const Duration(milliseconds: 1))
            .call,
      );
      var uploadingChanges = 0;
      a.coordinator.changes.listen((_) {
        if (a.outgoing?.phase == OutgoingPhase.uploading) uploadingChanges++;
      });
      final data = randomBytes(8 * mib, 118);
      await sendData(a, b, 'grande.bin', data);
      expect((await a.sentResult()).outcome, TransferOutcome.saved);
      final sent = [
        for (final view in a.outgoingSeen)
          if (view.phase == OutgoingPhase.uploading ||
              view.phase == OutgoingPhase.verifying)
            view.sentBytes,
      ];
      for (var i = 1; i < sent.length; i++) {
        expect(sent[i], greaterThanOrEqualTo(sent[i - 1]));
      }
      expect(sent.toSet().length, greaterThan(3));
      expect(sent.last, 8 * mib);
      expect(uploadingChanges, lessThanOrEqualTo(4));
      expect(
        File('${b.receiveDir}\\grande.bin').readAsBytesSync(),
        orderedEquals(data),
      );
    });
  });

  group('E87 RF-162 RF-163 during the upload', () {
    Future<void> watchUpload({
      String Function(String base)? receiveChild,
    }) async {
      final (a, b) = await stacks(
        receiverWrites: WriteThrottle(delay: const Duration(milliseconds: 8))
            .call,
        receiveChild: receiveChild,
      );
      a.followRealTime();
      b.followRealTime();
      final stopwatch = Stopwatch()..start();
      final senderMarks = <Duration>[];
      final receiverMarks = <Duration>[];
      a.coordinator.changes.listen((_) {
        if (a.outgoing?.phase == OutgoingPhase.uploading) {
          senderMarks.add(stopwatch.elapsed);
        }
      });
      b.coordinator.changes.listen((_) {
        if (b.incoming?.stage == IncomingStage.receiving) {
          receiverMarks.add(stopwatch.elapsed);
        }
      });
      final data = randomBytes(8 * mib, 87);
      await sendData(a, b, 'informe.bin', data);
      var looks = 0;
      var hidden = false;
      while (a.lastSent == null) {
        if (b.incoming?.stage == IncomingStage.receiving) {
          final top = namesIn(b.receiveDir);
          final inner = Directory(b.tempSub).existsSync()
              ? namesIn(b.tempSub)
              : const <String>[];
          if (b.incoming?.stage == IncomingStage.receiving) {
            expect(top, anyOf(isEmpty, [tempFolderName]));
            expect(inner.length, lessThanOrEqualTo(1));
            if (inner.isNotEmpty) {
              looks++;
              expect(top, [tempFolderName]);
              expect(inner.single, matches(tempName));
              if (attributesOf(b.tempSub) & FILE_ATTRIBUTE_HIDDEN != 0) {
                hidden = true;
              }
            }
          }
        }
        await Future<void>.delayed(const Duration(milliseconds: 40));
        if (stopwatch.elapsed > const Duration(seconds: 40)) {
          fail('the upload did not end');
        }
      }
      expect(a.lastSent!.outcome, TransferOutcome.saved);
      expect(looks, greaterThan(3));
      expect(hidden, isTrue);
      expect(senderMarks.length, greaterThanOrEqualTo(2));
      expect(receiverMarks.length, greaterThanOrEqualTo(2));
      for (final marks in [senderMarks, receiverMarks]) {
        for (var i = 1; i < marks.length; i++) {
          expect(
            marks[i] - marks[i - 1],
            lessThanOrEqualTo(const Duration(seconds: 1)),
          );
        }
      }
      expect((await b.receivedResult()).outcome, TransferOutcome.saved);
      expect(
        File('${b.receiveDir}\\informe.bin').readAsBytesSync(),
        orderedEquals(data),
      );
      await nothingLeft(b);
      expect(namesIn(b.receiveDir), ['informe.bin']);
    }

    test('8 MiB with reads of the folder: only the hidden subfolder with one '
        'temporary, and progress on both at least once a second', () async {
      await watchUpload();
    }, timeout: const Timeout(Duration(seconds: 90)));

    test('the same with a receive folder of more than 200 characters is '
        'saved intact', () async {
      late String folder;
      await watchUpload(
        receiveChild: (base) {
          final pad = 212 - base.length - 6;
          folder = 'long\\${'x' * pad}';
          return folder;
        },
      );
      expect(folder.length, greaterThan(100));
    }, timeout: const Timeout(Duration(seconds: 90)));
  });

  group('E117 RF-169 RF-171 a source that changes', () {
    test('a source cut short halfway ends as unreadable on both and the '
        'receiver keeps nothing', () async {
      final writes = WriteThrottle()..hold();
      final (a, b) = await stacks(receiverWrites: writes.call);
      final data = randomBytes(16 * mib, 117);
      final path = await sendData(a, b, 'informe.bin', data);
      await eventually(() => writes.calls >= 1, reason: 'upload started');
      await settle(const Duration(milliseconds: 300));
      expect(a.outgoing!.sentBytes, lessThan(8 * mib - 128 * kib));
      final file = File(path).openSync(mode: FileMode.append);
      file.truncateSync(8 * mib);
      file.closeSync();
      writes.open();
      final result = await a.sentResult();
      expect(result.outcome, TransferOutcome.unreadable);
      expect(result.outcome.kind, TransferResultKind.failed);
      expect(
        b.bodiesOn(ApiPaths.transferCancel).single['reason'],
        'unreadable',
      );
      expect((await b.receivedResult()).outcome, TransferOutcome.unreadable);
      await nothingLeft(b);
      expect(namesIn(b.receiveDir), isEmpty);
    });

    test('a source that changes with the same size is damaged on both and '
        'nothing is kept', () async {
      final (a, b) = await stacks();
      final original = randomBytes(mib, 171);
      final other = randomBytes(mib, 172);
      late String path;
      b.wrappers[ApiPaths.transferOffer] = (call, inner) async {
        await File(path).writeAsBytes(other, flush: true);
        return inner(call);
      };
      path = await sendData(a, b, 'informe.bin', original);
      final result = await a.sentResult();
      expect(result.outcome, TransferOutcome.damaged);
      expect((await b.receivedResult()).outcome, TransferOutcome.damaged);
      await nothingLeft(b);
      expect(namesIn(b.receiveDir), isEmpty);
    });
  });

  group('E99 RF-191 both directions at once', () {
    for (final size in const [0, 1, 8 * mib]) {
      test('A and B send each other $size bytes at the same time and both '
          'files are saved', () async {
        final (a, b) = await stacks(
          receiverWrites: WriteThrottle(delay: const Duration(milliseconds: 1))
              .call,
          senderWrites: WriteThrottle(delay: const Duration(milliseconds: 1))
              .call,
        );
        final fromA = randomBytes(size, 1);
        final fromB = randomBytes(size, 2);
        final pathA = await a.sourceFile('de-a.bin', fromA);
        final pathB = await b.sourceFile('de-b.bin', fromB);
        var overlap = false;
        final sampler = Timer.periodic(const Duration(milliseconds: 2), (_) {
          if (a.outgoing != null && a.incoming != null) overlap = true;
        });
        addTearDown(sampler.cancel);
        final starts = await Future.wait([a.send(b, pathA), b.send(a, pathB)]);
        expect(starts, [SendStart.started, SendStart.started]);
        final results = await Future.wait([
          a.sentResult(limit: const Duration(seconds: 20)),
          b.sentResult(limit: const Duration(seconds: 20)),
        ]);
        sampler.cancel();
        for (final result in results) {
          expect(result.outcome, TransferOutcome.saved);
        }
        expect((await a.receivedResult()).outcome, TransferOutcome.saved);
        expect((await b.receivedResult()).outcome, TransferOutcome.saved);
        expect(
          File('${b.receiveDir}\\de-a.bin').readAsBytesSync(),
          orderedEquals(fromA),
        );
        expect(
          File('${a.receiveDir}\\de-b.bin').readAsBytesSync(),
          orderedEquals(fromB),
        );
        if (size > 1) expect(overlap, isTrue);
        await nothingLeft(a);
        await nothingLeft(b);
      }, timeout: const Timeout(Duration(seconds: 60)));
    }
  });

  group('E100 RF-197 [SEG] nothing secret in the records', () {
    test('success, damaged, cancelled and unreadable never write a permit or '
        'the content in the records or in the views', () async {
      final writes = WriteThrottle();
      final (a, b) = await stacks(receiverWrites: writes.call);
      final permits = <String>[];
      String? swapPath;
      Uint8List? swapWith;
      b.wrappers[ApiPaths.transferOffer] = (call, inner) async {
        final path = swapPath;
        final other = swapWith;
        if (path != null && other != null) {
          await File(path).writeAsBytes(other, flush: true);
        }
        final reply = await inner(call);
        final permit = reply.json['permit'];
        if (permit is String) permits.add(permit);
        return reply;
      };
      final marker = 'NB-E100-${randomHex(8)}';
      Uint8List content(int length, int seed) => Uint8List.fromList([
        ...utf8.encode(marker),
        ...randomBytes(length, seed),
        ...utf8.encode(marker),
      ]);
      final views = <String>[];
      a.coordinator.changes.listen((_) {
        views
          ..add('${a.outgoing}')
          ..add('${a.lastSent}');
      });
      b.coordinator.changes.listen((_) {
        views
          ..add('${b.incoming}')
          ..add('${b.lastReceived}');
      });

      await sendData(a, b, 'uno.txt', content(64 * kib, 1));
      var last = await a.sentResult();
      expect(last.outcome, TransferOutcome.saved);

      swapPath = '${a.sourceDir}\\dos.txt';
      swapWith = content(64 * kib, 3);
      await sendData(a, b, 'dos.txt', content(64 * kib, 2));
      last = await a.sentResult(after: last);
      expect(last.outcome, TransferOutcome.damaged);
      swapPath = null;
      swapWith = null;

      writes.hold();
      final calls = writes.calls;
      await sendData(a, b, 'tres.txt', content(4 * mib, 4));
      await eventually(() => writes.calls > calls, reason: 'third upload');
      a.coordinator.cancelOutgoing();
      last = await a.sentResult(after: last);
      expect(last.outcome, TransferOutcome.cancelledHere);
      writes.open();
      await nothingLeft(b);

      writes.hold();
      final again = writes.calls;
      final path = await sendData(a, b, 'cuatro.txt', content(16 * mib, 5));
      await eventually(() => writes.calls > again, reason: 'fourth upload');
      await settle(const Duration(milliseconds: 300));
      final file = File(path).openSync(mode: FileMode.append);
      file.truncateSync(12 * mib);
      file.closeSync();
      writes.open();
      last = await a.sentResult(after: last);
      expect(last.outcome, TransferOutcome.unreadable);
      await nothingLeft(b);

      expect(permits, hasLength(4));
      final text = [...a.logs, ...b.logs, ...views].join('\n').toLowerCase();
      for (final permit in permits) {
        expect(text, isNot(contains(permit.toLowerCase())));
      }
      expect(text, isNot(contains(marker.toLowerCase())));
      expect(text, isNot(contains(a.base.toLowerCase())));
    }, timeout: const Timeout(Duration(seconds: 60)));
  });

  group('E62 RF-207 a drive without the mark', () {
    test('foreign with the remembered folder on it: the warning says so and '
        'both see saved without the mark, with no Zone.Identifier', () async {
      final (a, b) = await stacks(senderAtReceiver: PeerRelation.foreign);
      b.platform.noMarkSupport = true;
      await sendData(a, b, 'informe.txt', randomBytes(64 * kib, 62));
      await eventually(() => b.incoming?.stage == IncomingStage.warning);
      expect(b.incoming!.withoutMark, isTrue);
      b.coordinator.answerWarning(b.incoming!.sessionId, accept: true);
      final sent = await a.sentResult();
      expect(sent.outcome, TransferOutcome.savedWithoutMark);
      expect(sent.outcome.kind, TransferResultKind.saved);
      final received = await b.receivedResult();
      expect(received.outcome, TransferOutcome.savedWithoutMark);
      final saved = '${b.receiveDir}\\informe.txt';
      expect(File(saved).existsSync(), isTrue);
      expect(hasMark(saved), isFalse);
    });

    test('mine with the same folder: no warning and saved without the mark '
        'on both', () async {
      final (a, b) = await stacks();
      b.platform.noMarkSupport = true;
      await sendData(a, b, 'informe.txt', randomBytes(64 * kib, 63));
      expect((await a.sentResult()).outcome, TransferOutcome.savedWithoutMark);
      expect(
        (await b.receivedResult()).outcome,
        TransferOutcome.savedWithoutMark,
      );
      expect(
        b.incomingSeen.where((v) => v.stage == IncomingStage.warning),
        isEmpty,
      );
      expect(hasMark('${b.receiveDir}\\informe.txt'), isFalse);
    });
  });
}
