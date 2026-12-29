@TestOn('windows')
library;

import 'dart:async';

import 'package:nexus_bridges_core/src/node/node.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/transfer/transfer.dart'
    show SendStart, SendTarget;
import 'package:test/test.dart';

import 'attacks_harness.dart';
import 'transfer_stacks_harness.dart' show TransferStack, hostA, hostF;

const Timeout long = Timeout(Duration(minutes: 2));

void main() {
  group('[SEG] a hostile receiver cannot hang the sender', () {
    Future<(TransferStack, HostileReceiver, SendTarget, String)>
    hostile() async {
      final a = await TransferStack.start(name: 'A', address: hostA);
      final receiver = await HostileReceiver.start(hostF);
      await a.trust(receiver.identity, name: 'Hostil');
      final path = await a.sourceFile(
        'informe.bin',
        patternBytes(64 * kib, 25),
      );
      return (
        a,
        receiver,
        a.targetAt(
          receiver.address,
          receiver.port,
          fingerprint: receiver.fingerprint,
        ),
        path,
      );
    }

    for (final declared in const [true, false]) {
      final framing = declared ? 'a declared length' : 'chunked framing';
      final when = declared ? 'at the absolute 10 s' : 'at once';
      test('an answer to the offer with $framing that trickles one byte every '
          '200 ms ends in noContact $when', () async {
        final (a, receiver, target, path) = await hostile();
        receiver.onOffer = (request) =>
            receiver.trickle(request, declared: declared);
        final watch = Stopwatch()..start();

        expect(await a.sendTo(target, path), SendStart.started);
        final sent = await a.sentResult(limit: const Duration(seconds: 20));
        watch.stop();
        expect(sent.outcome, TransferOutcome.noContact);
        if (declared) {
          expect(watch.elapsed, greaterThan(const Duration(seconds: 9)));
          expect(watch.elapsed, lessThan(const Duration(seconds: 13)));
        } else {
          expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
        }
        expect(a.coordinator.sending, isFalse);
        expect(receiver.count(ApiPaths.transferUpload), 0);
      }, timeout: long);

      test('an answer of 1 MiB to the offer with $framing ends in noContact '
          'at once', () async {
        final (a, receiver, target, path) = await hostile();
        receiver.onOffer = (request) => receiver.answerJson(request, 200, {
          'state': 'waiting',
          'pad': 'x' * (1 << 20),
        }, declared: declared);
        final watch = Stopwatch()..start();

        expect(await a.sendTo(target, path), SendStart.started);
        final sent = await a.sentResult(limit: const Duration(seconds: 20));
        expect(sent.outcome, TransferOutcome.noContact);
        expect(watch.elapsed, lessThan(const Duration(seconds: 5)));
        expect(a.coordinator.sending, isFalse);
      }, timeout: long);
    }

    test(
      'an acceptance with a permit that is not 32 lowercase hex never '
      'reaches the upload, and a line break cannot inject a header',
      () async {
        final (a, receiver, target, path) = await hostile();
        final permits = <Object>[
          '${'0' * 32}\r\nX-Injected: 1',
          '0' * 31,
          '0' * 33,
          'ABCDEF0123456789ABCDEF0123456789',
          12345,
        ];
        for (final permit in permits) {
          receiver.onOffer = (request) => receiver.answerJson(request, 200, {
            'state': 'accepted',
            'permit': permit,
          });
          final before = a.coordinator.lastSent;
          expect(await a.sendTo(target, path), SendStart.started);
          final sent = await a.sentResult(
            after: before,
            limit: const Duration(seconds: 20),
          );
          expect(sent.outcome, TransferOutcome.noContact, reason: '$permit');
        }
        expect(receiver.count(ApiPaths.transferUpload), 0);
      },
      timeout: long,
    );
  });
}
