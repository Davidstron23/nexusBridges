import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:nexus_bridges_core/src/pairing/pairing.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/server/server.dart';
import 'package:nexus_bridges_core/src/transfer/transfer.dart';
import 'package:test/test.dart';

import 'transfer_stacks_harness.dart';
import 'sender_support.dart';

void main() {
  group('E163 RF-140 RF-240 the offer reply is lost', () {
    test('the sender ends as no contact and the receiver withdraws without a result', () async {
      final a = await TransferStack.start(name: 'A', address: hostA);
      final b = await TransferStack.start(name: 'B', address: hostB);
      final c = await TransferStack.start(name: 'C', address: hostC);
      final d = await TransferStack.start(
        name: 'D',
        address: InternetAddress('127.0.0.15'),
      );
      await link(a, b, senderAtReceiver: PeerRelation.foreign);
      await link(c, d);
      final release = heldGate<void>(null);
      final lost = <String, ApiReply>{};
      for (final receiver in [b, d]) {
        receiver.wrappers[ApiPaths.transferOffer] = (call, inner) async {
          final reply = await inner(call);
          lost[receiver.name] = reply;
          await reply.afterResponse?.call();
          await release.future;
          return ApiReply(reply.status, reply.json);
        };
      }
      final pathA = await a.sourceFile('informe.pdf', bytesOf(1536));
      final pathC = await c.sourceFile('informe.pdf', bytesOf(1536));
      expect(await a.send(b, pathA), SendStart.started);
      expect(await c.send(d, pathC), SendStart.started);
      await eventually(() => b.incoming?.stage == IncomingStage.warning);
      await eventually(() => d.incoming?.stage == IncomingStage.waitingData);
      expect(lost['B']!.status, 202);
      expect(lost['D']!.status, 200);
      final results = await Future.wait([
        a.sentResult(limit: const Duration(seconds: 14)),
        c.sentResult(limit: const Duration(seconds: 14)),
      ]);
      for (final result in results) {
        expect(result.outcome, TransferOutcome.noContact);
      }
      for (final receiver in [b, d]) {
        await eventually(
          () => receiver.events.whereType<PeerCancelledTransfer>().isNotEmpty,
          reason: '${receiver.name} notice',
        );
        expect(receiver.incoming, isNull);
        expect(receiver.lastReceived, isNull);
        final offer = receiver.bodiesOn(ApiPaths.transferOffer).single;
        expect(receiver.bodiesOn(ApiPaths.transferCancel).single, {
          'transfer': offer['transfer'],
          'reason': 'no_contact',
        });
      }
      final transfer =
          d.bodiesOn(ApiPaths.transferOffer).single['transfer']! as String;
      final after = await rawWait(c.identity, c.address, d, transfer);
      expect(after, isNotNull);
      expect(after!.status, 200);
      expect(jsonDecode(utf8.decode(after.body)), {'state': 'cancelled'});
      release.complete();
    }, timeout: const Timeout(Duration(seconds: 45)));
  });
}
