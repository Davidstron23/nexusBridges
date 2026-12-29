import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:nexus_bridges_core/src/pairing/pairing.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/transfer/transfer.dart';
import 'package:test/test.dart';

import '../server/api_server_harness.dart' show freePort;
import 'transfer_stacks_harness.dart';
import 'sender_support.dart';

void main() {
  group('E103 RF-134 only on request', () {
    test(
      'two stacks with network and pairing changes never offer anything',
      () async {
        final (a, b) = await pairOfStacks();
        for (var i = 0; i < 15; i++) {
          a.clock.advance(const Duration(seconds: 1));
          b.clock.advance(const Duration(seconds: 1));
          if (i.isEven) {
            await a.server.syncInterfaces(const []);
            await a.server.syncInterfaces([a.iface]);
          } else {
            await b.forget(a.fingerprint);
            await b.trust(a.identity);
          }
          await settle(const Duration(milliseconds: 60));
        }
        expect(a.offersReceived, 0);
        expect(b.offersReceived, 0);
        expect(a.handledTotal, 0);
        expect(b.handledTotal, 0);
        expect(a.picker.fileCalls, 0);
        expect(b.picker.fileCalls, 0);
        expect(a.lastSent, isNull);
        expect(b.lastSent, isNull);
        expect(a.outgoingSeen, isEmpty);
        expect(b.outgoingSeen, isEmpty);
      },
    );
  });

  group('E104 RF-133 the picker is closed', () {
    test(
      'nothing is chosen, nothing is sent and the last send stays',
      () async {
        final (a, b) = await pairOfStacks();
        final lnk = await a.sourceFile('acceso.lnk', bytesOf(16));
        expect(await a.send(b, lnk), SendStart.started);
        final before = a.lastSent;
        expect(before!.outcome, TransferOutcome.blockedType);
        final target = a.targetOf(b);
        a.picker.next = null;
        expect(
          await a.coordinator.sendFile(target, refresh: () => target),
          SendStart.nothingChosen,
        );
        expect(identical(a.lastSent, before), isTrue);
        expect(a.outgoing, isNull);
        expect(a.coordinator.sending, isFalse);
        expect(a.coordinator.busy, isFalse);
        a.picker.next = '';
        expect(
          await a.coordinator.sendFile(target, refresh: () => target),
          SendStart.nothingChosen,
        );
        a.picker
          ..next = lnk
          ..failure = StateError('picker broke');
        expect(
          await a.coordinator.sendFile(target, refresh: () => target),
          SendStart.nothingChosen,
        );
        expect(identical(a.lastSent, before), isTrue);
        expect(a.logs, contains('file picker failed: StateError'));
        await settle();
        expect(b.handledTotal, 0);
        expect(a.picker.fileCalls, 4);
        expect(a.outgoingSeen, isEmpty);
      },
    );
  });

  group('E110 RF-141 already sending', () {
    test(
      'a second send while the picker is open does not open it again',
      () async {
        final (a, b) = await pairOfStacks(
          senderAtReceiver: PeerRelation.foreign,
        );
        final path = await a.sourceFile('informe.pdf', bytesOf(1024));
        final target = a.targetOf(b);
        a.picker
          ..gate = heldGate<void>(null)
          ..next = path;
        final first = a.coordinator.sendFile(target, refresh: () => target);
        await eventually(() => a.picker.fileCalls == 1);
        expect(a.coordinator.sending, isTrue);
        expect(a.coordinator.busy, isTrue);
        expect(a.outgoing, isNull);
        expect(
          await a.coordinator.sendFile(target, refresh: () => target),
          SendStart.alreadySending,
        );
        expect(a.picker.fileCalls, 1);
        a.picker.gate!.complete();
        a.picker.gate = null;
        expect(await first, SendStart.started);
        await a.phase(OutgoingPhase.waiting);
        expect(b.offersReceived, 1);
      },
    );

    test(
      'a second send while one is waiting is refused without the picker',
      () async {
        final (a, b) = await pairOfStacks(
          senderAtReceiver: PeerRelation.foreign,
        );
        final first = await a.sourceFile('informe.pdf', bytesOf(1024));
        final second = await a.sourceFile('otro.pdf', bytesOf(2048));
        expect(await a.send(b, first), SendStart.started);
        await a.phase(OutgoingPhase.waiting);
        final view = a.outgoing;
        expect(await a.send(b, second), SendStart.alreadySending);
        expect(a.picker.fileCalls, 1);
        expect(a.outgoing, view);
        expect(a.outgoing!.fileName, 'informe.pdf');
        expect(a.lastSent, isNull);
        await settle();
        expect(b.offersReceived, 1);
      },
    );
  });

  group('E164 RF-132 RF-240 after the file is chosen', () {
    test(
      'unpaired while the picker was open ends as unpaired without an offer',
      () async {
        final (a, b) = await pairOfStacks();
        final path = await a.sourceFile('informe.pdf', bytesOf(1024));
        final target = a.targetOf(b);
        a.picker
          ..gate = heldGate<void>(null)
          ..next = path;
        final start = a.coordinator.sendFile(target, refresh: () => target);
        await eventually(() => a.picker.fileCalls == 1);
        await a.forget(b.fingerprint);
        a.picker.gate!.complete();
        expect(await start, SendStart.started);
        final result = a.lastSent!;
        expect(result.direction, TransferDirection.outgoing);
        expect(result.outcome, TransferOutcome.unpaired);
        expect(result.peerFingerprint, b.fingerprint);
        expect(result.peerName, isNull);
        expect(result.fileName, 'informe.pdf');
        expect(result.canReveal, isFalse);
        expect(a.outgoing, isNull);
        expect(a.coordinator.sending, isFalse);
        await settle();
        expect(a.outgoingSeen, isEmpty);
        expect(a.platform.dangerousAsked, isEmpty);
        expect(b.handledTotal, 0);
      },
    );

    test('a target without address after picking ends as no contact without an offer', () async {
      final (a, b) = await pairOfStacks();
      final path = await a.sourceFile('informe.pdf', bytesOf(1024));
      a.picker.next = path;
      expect(
        await a.coordinator.sendFile(a.targetOf(b), refresh: () => null),
        SendStart.started,
      );
      final result = a.lastSent!;
      expect(result.outcome, TransferOutcome.noContact);
      expect(result.peerName, 'Sobremesa');
      expect(a.outgoing, isNull);
      await settle();
      expect(a.outgoingSeen, isEmpty);
      expect(b.handledTotal, 0);
    });

    test('a refresh that throws ends as no contact', () async {
      final (a, b) = await pairOfStacks();
      final path = await a.sourceFile('informe.pdf', bytesOf(1024));
      a.picker.next = path;
      expect(
        await a.coordinator.sendFile(
          a.targetOf(b),
          refresh: () => throw StateError('registry'),
        ),
        SendStart.started,
      );
      expect(a.lastSent!.outcome, TransferOutcome.noContact);
      expect(a.logs, contains('send target refresh failed: StateError'));
      await settle();
      expect(b.handledTotal, 0);
    });

    test(
      'closing the coordinator with the picker open starts nothing',
      () async {
        final (a, b) = await pairOfStacks();
        final path = await a.sourceFile('informe.pdf', bytesOf(1024));
        final target = a.targetOf(b);
        a.picker
          ..gate = heldGate<void>(null)
          ..next = path;
        final start = a.coordinator.sendFile(target, refresh: () => target);
        await eventually(() => a.picker.fileCalls == 1);
        await a.coordinator.close();
        a.picker.gate!.complete();
        expect(await start, SendStart.nothingChosen);
        expect(a.lastSent, isNull);
        expect(a.outgoing, isNull);
        await settle();
        expect(b.handledTotal, 0);
      },
    );

    test('the refreshed target is the one that gets the offer', () async {
      final (a, b) = await pairOfStacks();
      final path = await a.sourceFile('informe.pdf', bytesOf(1024));
      final stale = a.targetAt(
        b.address,
        await freePort(address: b.address),
        fingerprint: b.fingerprint,
      );
      expect(
        await a.sendTo(stale, path, refresh: () => a.targetOf(b)),
        SendStart.started,
      );
      expect((await a.sentResult()).outcome, TransferOutcome.saved);
      expect(b.offersReceived, 1);
      expect(b.handledOn(ApiPaths.transferUpload), 1);
    });
  });

  group('E113 RF-213 the peer leaving the view does not cut the send', () {
    test('refresh is asked once and the send goes on to the end without '
        'it', () async {
      final (a, b) = await pairOfStacks(senderAtReceiver: PeerRelation.foreign);
      final path = await a.sourceFile('informe.pdf', bytesOf(1024));
      final target = a.targetOf(b);
      var visible = true;
      var refreshes = 0;
      expect(
        await a.sendTo(
          target,
          path,
          refresh: () {
            refreshes++;
            return visible ? target : null;
          },
        ),
        SendStart.started,
      );
      visible = false;
      await a.phase(OutgoingPhase.waiting);
      await eventually(() => b.incoming?.stage == IncomingStage.warning);
      b.coordinator.answerWarning(b.incoming!.sessionId, accept: true);
      expect((await a.sentResult()).outcome, TransferOutcome.saved);
      expect(refreshes, 1);
      expect(b.lastReceived!.outcome, TransferOutcome.saved);
    });
  });

  group('E105 RF-211 RF-212 [SEG] name and type before preparing', () {
    test('a blocked type is refused without reading it', () async {
      final (a, b) = await pairOfStacks();
      final path = await a.sourceFile('x.lnk', bytesOf(64));
      await lockExclusively(path);
      expect(await a.send(b, path), SendStart.started);
      final result = a.lastSent!;
      expect(result.outcome, TransferOutcome.blockedType);
      expect(result.fileName, 'x.lnk');
      expect(result.peerName, 'Sobremesa');
      expect(a.outgoing, isNull);
      expect(a.coordinator.sending, isFalse);
      await settle();
      expect(a.outgoingSeen, isEmpty);
      expect(a.platform.dangerousAsked, isEmpty);
      expect(b.handledTotal, 0);
    });

    test(
      'a name with U+202E is refused as invalid without reading it',
      () async {
        final (a, b) = await pairOfStacks();
        final path = await a.sourceFile('informe${rlo}txt.pdf', bytesOf(64));
        await lockExclusively(path);
        expect(await a.send(b, path), SendStart.started);
        final result = a.lastSent!;
        expect(result.outcome, TransferOutcome.invalidName);
        expect(result.fileName, 'informe${replacement}txt.pdf');
        expect(result.fileName, isNot(contains(rlo)));
        expect(result.isProgram, isFalse);
        expect(a.outgoing, isNull);
        final disguised = '${a.sourceDir}\\factura${rlo}fdp.exe';
        expect(await a.send(b, disguised), SendStart.started);
        final program = a.lastSent!;
        expect(program.outcome, TransferOutcome.invalidName);
        expect(program.fileName, 'factura${replacement}fdp.exe');
        expect(program.isProgram, isTrue);
        expect(a.outgoing, isNull);
        await settle();
        expect(a.outgoingSeen, isEmpty);
        expect(a.platform.dangerousAsked, isEmpty);
        expect(b.handledTotal, 0);
      },
    );

    test('a reserved name is refused before touching the disk', () async {
      final (a, b) = await pairOfStacks();
      expect(await a.send(b, '${a.sourceDir}\\CON.txt'), SendStart.started);
      expect(a.lastSent!.outcome, TransferOutcome.invalidName);
      await settle();
      expect(a.outgoingSeen, isEmpty);
      expect(b.handledTotal, 0);
    });
  });

  group('E106 RF-135 RF-136 RF-138 preparing', () {
    test(
      'a 3 MiB file is prepared and offered with its size and digest',
      () async {
        final (a, b) = await pairOfStacks();
        final typeGate = heldGate<void>(null);
        a.platform.dangerous = (_) => typeGate.future.then((_) => false);
        final data = bytesOf(3 * 1024 * 1024);
        final path = await a.sourceFile('informe.pdf', data);
        expect(await a.send(b, path), SendStart.started);
        final preparing = a.outgoing!;
        expect(preparing.phase, OutgoingPhase.preparing);
        expect(preparing.size, 0);
        expect(preparing.fileName, 'informe.pdf');
        expect(preparing.peerFingerprint, b.fingerprint);
        expect(preparing.peerName, 'Sobremesa');
        expect(preparing.isProgram, isFalse);
        expect(preparing.sentBytes, 0);
        expect(preparing.cancelling, isFalse);
        expect(a.coordinator.sending, isTrue);
        expect(a.coordinator.busy, isTrue);
        await settle(const Duration(milliseconds: 300));
        expect(a.outgoing!.phase, OutgoingPhase.preparing);
        expect(b.offersReceived, 0);
        typeGate.complete();
        expect((await a.sentResult()).outcome, TransferOutcome.saved);
        final offers = b.bodiesOn(ApiPaths.transferOffer);
        expect(offers, hasLength(1));
        final offer = offers.single;
        expect(offer.keys.toSet(), {
          'protocol',
          'transfer',
          'name',
          'size',
          'sha256',
        });
        expect(offer['protocol'], protocolVersion);
        expect(offer['transfer'], matches(hex32));
        expect(offer['name'], 'informe.pdf');
        expect(offer['size'], 3 * 1024 * 1024);
        expect(offer['sha256'], sha256.convert(data).toString());
        expect(
          a.phasesSeen.toSet(),
          containsAll([OutgoingPhase.preparing, OutgoingPhase.uploading]),
        );
        for (final view in a.outgoingSeen) {
          expect(
            view.size,
            view.phase == OutgoingPhase.preparing ? 0 : 3 * 1024 * 1024,
          );
        }
        expect(b.incomingSeen, isNotEmpty);
        expect(b.incomingSeen.map((v) => v.size).toSet(), {3 * 1024 * 1024});
        expect(b.lastReceived!.outcome, TransferOutcome.saved);
      },
    );

    test('cancelling while preparing ends at once as cancelled here', () async {
      final (a, b) = await pairOfStacks();
      a.platform.dangerous = (_) => heldGate<bool>(false).future;
      final path = await a.sourceFile('informe.pdf', bytesOf(64 * 1024));
      expect(await a.send(b, path), SendStart.started);
      expect(a.outgoing!.phase, OutgoingPhase.preparing);
      a.coordinator.cancelOutgoing();
      expect(a.outgoing, isNull);
      expect(a.coordinator.sending, isFalse);
      final result = a.lastSent!;
      expect(result.outcome, TransferOutcome.cancelledHere);
      expect(result.outcome.kind, TransferResultKind.cancelled);
      await settle(const Duration(milliseconds: 1300));
      expect(identical(a.lastSent, result), isTrue);
      expect(b.handledTotal, 0);
    });

    test('cancelling during the digest of a big file sends nothing', () async {
      final (a, b) = await pairOfStacks();
      final path = await a.sourceFile('video.mp4', bytesOf(48 * 1024 * 1024));
      expect(await a.send(b, path), SendStart.started);
      expect(a.outgoing!.phase, OutgoingPhase.preparing);
      a.coordinator.cancelOutgoing();
      expect(a.lastSent!.outcome, TransferOutcome.cancelledHere);
      await settle(const Duration(milliseconds: 1500));
      expect(a.lastSent!.outcome, TransferOutcome.cancelledHere);
      expect(a.outgoing, isNull);
      expect(b.handledTotal, 0);
      await eventually(() {
        try {
          File(path).deleteSync();
          return true;
        } on FileSystemException {
          return false;
        }
      }, reason: 'the source is released');
    });
  });

  group('E107 RF-137 unreadable source', () {
    test('a file locked by another program ends as unreadable', () async {
      final (a, b) = await pairOfStacks();
      final path = await a.sourceFile('informe.pdf', bytesOf(4096));
      await lockExclusively(path);
      expect(await a.send(b, path), SendStart.started);
      final result = await a.sentResult();
      expect(result.outcome, TransferOutcome.unreadable);
      expect(result.fileName, 'informe.pdf');
      expect(a.phasesSeen.toSet(), {OutgoingPhase.preparing});
      await settle();
      expect(b.handledTotal, 0);
    });

    test(
      'a file that disappeared before preparing ends as unreadable',
      () async {
        final (a, b) = await pairOfStacks();
        expect(
          await a.send(b, '${a.sourceDir}\\ya-no-esta.pdf'),
          SendStart.started,
        );
        expect((await a.sentResult()).outcome, TransferOutcome.unreadable);
        await settle();
        expect(b.handledTotal, 0);
      },
    );
  });

  group('E188 [SEG] RF-137 no paths in the records', () {
    test('the unreadable record has the exception type and no path', () async {
      final (a, b) = await pairOfStacks();
      final folderTag = 'nb-e188-${randomHex(8)}';
      final fileTag = 'informe-${randomHex(8)}';
      final folder = Directory('${a.sourceDir}\\$folderTag')..createSync();
      final path = '${folder.path}\\$fileTag.txt';
      await File(path).writeAsBytes(bytesOf(2048), flush: true);
      await lockExclusively(path);
      expect(await a.send(b, path), SendStart.started);
      expect((await a.sentResult()).outcome, TransferOutcome.unreadable);
      await settle();
      final records = [...a.logs, ...b.logs];
      expect(
        records,
        contains(matches(RegExp(r'^send source unreadable: \w*Exception$'))),
      );
      final text = records.join('\n');
      expect(text, isNot(contains(folderTag)));
      expect(text, isNot(contains(fileTag)));
      expect(text, isNot(contains(a.base)));
      final user = Platform.environment['USERNAME'] ?? '';
      if (user.isNotEmpty) {
        expect(text.toLowerCase(), isNot(contains(user.toLowerCase())));
      }
    });

    test('the permit and the path never reach the records, also after the '
        'upload', () async {
      final (a, b) = await pairOfStacks();
      String? granted;
      b.wrappers[ApiPaths.transferOffer] = (call, inner) async {
        final reply = await inner(call);
        granted = reply.json['permit'] as String?;
        return reply;
      };
      final path = await a.sourceFile('informe.pdf', bytesOf(4096));
      expect(await a.send(b, path), SendStart.started);
      expect((await a.sentResult()).outcome, TransferOutcome.saved);
      expect(granted, matches(hex32));
      expect(b.handledOn(ApiPaths.transferUpload), 1);
      await a.coordinator.close();
      await b.coordinator.close();
      final text = [...a.logs, ...b.logs].join('\n');
      expect(text, isNot(contains(granted!)));
      expect(text, isNot(contains(a.sourceDir)));
      expect(text, isNot(contains(b.receiveDir)));
      expect(text, isNot(contains('informe.pdf')));
    });
  });

  group('E108 RF-139 [SEG] fingerprint of the receiver', () {
    test('another identity at the receiver address gets nothing and ends as no contact', () async {
      final (a, b) = await pairOfStacks();
      final c = await TransferStack.start(name: 'C', address: hostC);
      await link(a, c);
      final path = await a.sourceFile('informe.pdf', bytesOf(1024));
      final impostor = a.targetAt(
        c.address,
        c.port,
        fingerprint: b.fingerprint,
      );
      expect(await a.sendTo(impostor, path), SendStart.started);
      final result = await a.sentResult();
      expect(result.outcome, TransferOutcome.noContact);
      expect(result.peerFingerprint, b.fingerprint);
      await settle(const Duration(milliseconds: 400));
      expect(c.handledTotal, 0);
      expect(b.handledTotal, 0);
      expect(c.incomingSeen, isEmpty);
    });
  });

  group('E190 RF-232 program according to Windows on the sender', () {
    test('a type Windows calls dangerous is a program on both sides', () async {
      final (a, b) = await pairOfStacks(senderAtReceiver: PeerRelation.foreign);
      final typeGate = heldGate<bool>(false);
      a.platform.dangerous = (extension) =>
          extension == '.chm' ? typeGate.future : Future.value(false);
      b.platform.dangerous = (extension) async => extension == '.chm';
      bool? programAtOffer;
      b.wrappers[ApiPaths.transferOffer] = (call, inner) {
        programAtOffer = a.outgoing?.isProgram;
        return inner(call);
      };
      final path = await a.sourceFile('x.chm', bytesOf(2048));
      expect(await a.send(b, path), SendStart.started);
      expect(a.outgoing!.phase, OutgoingPhase.preparing);
      expect(a.outgoing!.isProgram, isFalse);
      typeGate.complete(true);
      await eventually(() => a.outgoing?.isProgram == true);
      await a.phase(OutgoingPhase.waiting);
      expect(programAtOffer, isTrue);
      for (final view in a.outgoingSeen) {
        if (view.phase != OutgoingPhase.preparing) {
          expect(view.isProgram, isTrue);
        }
      }
      await eventually(() => b.incoming?.stage == IncomingStage.warning);
      expect(b.incoming!.isProgram, isTrue);
      b.coordinator.answerWarning(b.incoming!.sessionId, accept: false);
      final result = await a.sentResult();
      expect(result.outcome, TransferOutcome.declined);
      expect(result.isProgram, isTrue);
      expect(result.fileName, 'x.chm');
      expect(b.lastReceived!.isProgram, isTrue);
      expect(a.platform.dangerousAsked, ['.chm']);
    });

    test('a type check that never answers falls back after 1 s', () async {
      final (a, b) = await pairOfStacks();
      a.platform.dangerous = (_) => heldGate<bool>(false).future;
      final path = await a.sourceFile('x.chm', bytesOf(2048));
      final stopwatch = Stopwatch()..start();
      expect(await a.send(b, path), SendStart.started);
      await eventually(() => b.offersReceived == 1);
      expect(stopwatch.elapsed, greaterThan(const Duration(milliseconds: 900)));
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 4)));
      final result = await a.sentResult();
      expect(result.outcome, TransferOutcome.saved);
      expect(result.isProgram, isFalse);
      expect(
        a.outgoingSeen.where((v) => v.phase != OutgoingPhase.preparing),
        everyElement(
          isA<OutgoingTransferView>().having(
            (v) => v.isProgram,
            'isProgram',
            isFalse,
          ),
        ),
      );
    });

    test('the fixed list makes a program without asking Windows', () async {
      final (a, b) = await pairOfStacks(senderAtReceiver: PeerRelation.foreign);
      final path = await a.sourceFile('setup.exe', bytesOf(2048));
      expect(await a.send(b, path), SendStart.started);
      expect(a.outgoing!.isProgram, isTrue);
      await a.phase(OutgoingPhase.waiting);
      expect(a.outgoing!.isProgram, isTrue);
      expect(a.platform.dangerousAsked, isEmpty);
    });
  });
}
