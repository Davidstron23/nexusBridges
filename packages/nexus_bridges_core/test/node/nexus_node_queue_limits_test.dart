@TestOn('windows')
library;

import 'dart:async';

import 'package:nexus_bridges_core/src/node/node.dart';
import 'package:nexus_bridges_core/src/pairing/pairing.dart' show PeerRelation;
import 'package:test/test.dart';

import '../support/infra.dart' show scaled;
import 'transfer_nodes_harness.dart';

const Duration _queueWait = Duration(seconds: 60);

List<int> _bytes(int length, [int seed = 0]) =>
    List<int>.generate(length, (i) => (i + seed) % 251);

Future<SendQueuesView> _finished(TransferNode node, {Duration? limit}) async {
  final s = await node.until(
    (s) =>
        s.queues != null &&
        s.queues!.finished &&
        s.sendingTo == null &&
        s.outgoing == null,
    limit: limit ?? scaled(_queueWait),
    reason: '${node.name} queues finished',
  );
  return s.queues!;
}

List<TransferOutcome?> _outcomes(List<QueueItemView> items) => [
  for (final item in items) item.outcome,
];

void main() {
  group('E587, R120: limits by relation on a queue', () {
    test('15 loose files from a foreign sender with every warning accepted: '
        'the 13th is refused by rate, waits, is sent again and every file '
        'arrives once with one warning each', () async {
      final (a, b) = await transferNodes(aAtB: PeerRelation.foreign);
      final answered = <String>{};
      final accept = b.node.states.listen((s) {
        final incoming = s.incoming;
        if (incoming != null &&
            incoming.stage == IncomingStage.warning &&
            answered.add(incoming.sessionId)) {
          b.node.answerIncoming(incoming.sessionId, accept: true);
        }
      });
      addTearDown(accept.cancel);
      final paths = [
        for (var i = 1; i <= 15; i++)
          await a.sourceFile('f${'$i'.padLeft(2, '0')}.txt', _bytes(i)),
      ];

      expect(await a.node.sendPaths(b.fingerprint, paths), SendResult.started);

      await a.until(
        (s) =>
            s.outgoing == null &&
            s.queues?.delivered == 12 &&
            s.queues!.loose[12].state == QueueItemState.pending,
        limit: scaled(_queueWait),
        reason: 'the 13th refused and waiting',
      );
      b.clock.advance(const Duration(seconds: 61));

      final view = await _finished(a, limit: scaled(_queueWait * 2));
      expect(_outcomes(view.loose), everyElement(TransferOutcome.saved));
      expect(view.delivered, 15);
      expect(answered, hasLength(15));
      expect(b.filesIn(b.recvDir).toSet(), {
        for (var i = 1; i <= 15; i++) 'f${'$i'.padLeft(2, '0')}.txt',
      });
      expect(b.filesIn(b.recvDir), hasLength(15));
    }, timeout: const Timeout(Duration(minutes: 4)));

    test('the same 15 files from a "mine" sender all arrive', () async {
      final (a, b) = await transferNodes();
      final paths = [
        for (var i = 1; i <= 15; i++)
          await a.sourceFile('f${'$i'.padLeft(2, '0')}.txt', _bytes(i)),
      ];

      expect(await a.node.sendPaths(b.fingerprint, paths), SendResult.started);

      final view = await _finished(a, limit: scaled(_queueWait * 2));
      expect(_outcomes(view.loose), everyElement(TransferOutcome.saved));
      expect(view.delivered, 15);
      expect(b.filesIn(b.recvDir), hasLength(15));
    }, timeout: const Timeout(Duration(minutes: 4)));
  });
}
