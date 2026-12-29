@TestOn('windows')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/transfer/transfer.dart';
import 'package:test/test.dart';

import '../node/transfer_nodes_harness.dart' as nodes;
import 'transfer_stacks_harness.dart';

const Timeout _limit = Timeout(Duration(seconds: 60));

const int _size = 12 * 1024 * 1024;

Uint8List _bytes(int seed) {
  final bytes = Uint8List(_size);
  for (var i = 0; i < _size; i++) {
    bytes[i] = (i * 31 + (i >> 12) + seed) & 0xFF;
  }
  return bytes;
}

Future<(TransferStack, TransferStack, WriteThrottle)> _stacks() async {
  final writes = WriteThrottle();
  final a = await TransferStack.start(
    name: 'A',
    address: hostA,
    idleTimeout: const Duration(seconds: 2),
    confirmTimeout: const Duration(seconds: 2),
  );
  final b = await TransferStack.start(
    name: 'B',
    address: hostB,
    writeBytes: writes.call,
  );
  await link(a, b);
  a.followRealTime();
  return (a, b, writes);
}

Future<void> _receiving(TransferStack b) => eventually(
  () => (b.incoming?.receivedBytes ?? 0) > 0,
  reason: 'receiving bytes',
);

Future<void> _nothingLeft(TransferStack b) => eventually(
  () => Directory(b.receiveDir).listSync().isEmpty,
  reason: 'the receive folder is empty',
);

void main() {
  test('revoking mid receive cuts the upload and leaves nothing', () async {
    final (a, b, writes) = await _stacks();
    final path = await a.sourceFile('f.bin', _bytes(1));
    writes.delay = const Duration(milliseconds: 100);
    await a.send(b, path);
    await _receiving(b);

    final watch = Stopwatch()..start();
    await b.forget(a.fingerprint);
    await b.server.rebuildTrust();

    final received = await b.receivedResult();
    expect(received.outcome, TransferOutcome.connectionLost);
    expect(watch.elapsed, lessThan(const Duration(seconds: 1)));
    expect((await a.sentResult()).outcome, isNot(TransferOutcome.saved));
    await _nothingLeft(b);
  }, timeout: _limit);

  for (final fromSender in [true, false]) {
    test('cancelling mid receive from the '
        '${fromSender ? 'sender' : 'receiver'} leaves nothing and the next '
        'file is saved', () async {
      final (a, b, writes) = await _stacks();
      final path = await a.sourceFile('f.bin', _bytes(2));
      writes.delay = const Duration(milliseconds: 100);
      await a.send(b, path);
      await _receiving(b);

      if (fromSender) {
        a.coordinator.cancelOutgoing();
      } else {
        b.coordinator.cancelIncoming(b.incoming!.sessionId);
      }

      final sent = await a.sentResult();
      final received = await b.receivedResult();
      expect(
        sent.outcome,
        fromSender
            ? TransferOutcome.cancelledHere
            : TransferOutcome.cancelledByPeer,
      );
      expect(
        received.outcome,
        fromSender
            ? TransferOutcome.cancelledByPeer
            : TransferOutcome.cancelledHere,
      );
      await _nothingLeft(b);

      writes.delay = Duration.zero;
      await a.send(b, path);
      final next = await b.receivedResult(after: received);
      expect(next.outcome, TransferOutcome.saved);
    }, timeout: _limit);
  }

  test('if the server isolate dies mid receive the file fails with a result, '
      'and the same port receives again', () async {
    final (a, b, writes) = await _stacks();
    final content = _bytes(3);
    final path = await a.sourceFile('f.bin', content);
    final port = b.port;
    writes.delay = const Duration(milliseconds: 100);
    await a.send(b, path);
    await _receiving(b);

    b.server.terminateListeners();

    final received = await b.receivedResult();
    expect(received.outcome, TransferOutcome.connectionLost);
    final sent = await a.sentResult();
    expect(sent.outcome, isNot(TransferOutcome.saved));
    await _nothingLeft(b);

    writes.delay = Duration.zero;
    await eventually(
      () => b.logs.where((l) => l.startsWith('listening on')).length == 2,
      limit: const Duration(seconds: 12),
      reason: 'listener reopened',
    );
    expect(b.port, port);
    await a.send(b, path);
    final next = await b.receivedResult(after: received);
    expect(next.outcome, TransferOutcome.saved);
    expect(File('${b.receiveDir}\\f.bin').readAsBytesSync(), content);
  }, timeout: _limit);

  test(
    'a file whose bytes do not match the offered hash is not kept',
    () async {
      final (a, b, _) = await _stacks();
      final path = await a.sourceFile('f.bin', _bytes(4));
      b.wrappers[ApiPaths.transferOffer] = (call, inner) async {
        final file = await File(path).open(mode: FileMode.append);
        await file.setPosition(_size - 1);
        await file.writeByte(_bytes(4).last ^ 1);
        await file.close();
        return inner(call);
      };
      await a.send(b, path);

      expect((await a.sentResult()).outcome, TransferOutcome.damaged);
      expect((await b.receivedResult()).outcome, TransferOutcome.damaged);
      await _nothingLeft(b);
    },
    timeout: _limit,
  );

  test('two files in a row arrive whole', () async {
    final (a, b, _) = await _stacks();
    TransferResultView? last;
    for (final seed in [5, 6]) {
      final content = _bytes(seed);
      await a.send(b, await a.sourceFile('$seed.bin', content));
      last = await b.receivedResult(after: last);
      expect(last.outcome, TransferOutcome.saved);
      expect(File('${b.receiveDir}\\$seed.bin').readAsBytesSync(), content);
    }
  }, timeout: _limit);

  test('closing the app mid receive ends in time, frees the port and leaves '
      'nothing', () async {
    final (a, b) = await nodes.transferNodes();
    b.writes.delay = const Duration(milliseconds: 100);
    await a.send(b, await a.sourceFile('f.bin', _bytes(7)));
    await eventually(
      () => (b.state.incoming?.receivedBytes ?? 0) > 0,
      reason: 'receiving bytes',
    );

    final watch = Stopwatch()..start();
    await b.stop();

    expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
    expect(await nodes.tcpPortFree(b.address, b.port), isTrue);
    expect(Directory(b.recvDir).listSync(), isEmpty);
    final sent = await a.sentResult(limit: const Duration(seconds: 30));
    expect(sent.outcome, isNot(TransferOutcome.saved));
  }, timeout: _limit);
}
