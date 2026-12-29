import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:ffi/ffi.dart';
import 'package:nexus_bridges_core/src/pairing/pairing.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/transfer/folders.dart'
    show tempPrefix, tempSuffix;
import 'package:nexus_bridges_core/src/transfer/transfer.dart';
import 'package:test/test.dart';
import 'package:win32/win32.dart';

import '../support/infra.dart' show scaled;
import 'transfer_stacks_harness.dart';

const int kib = 1024;

const int mib = 1048576;

const FaceAnswer notFound = (404, {'error': 'not_found'});

final RegExp tempName = RegExp(
  '^${RegExp.escape(tempPrefix)}[0-9a-f]{32}${RegExp.escape(tempSuffix)}\$',
);

Uint8List randomBytes(int length, int seed) {
  final random = Random(seed);
  final bytes = Uint8List(length);
  for (var i = 0; i < length; i++) {
    bytes[i] = random.nextInt(256);
  }
  return bytes;
}

String digestOf(List<int> bytes) => sha256.convert(bytes).toString();

int attributesOf(String path) => using((arena) {
  final Win32Result(:value) = GetFileAttributes(arena.pcwstr(path));
  return value;
});

bool hasMark(String path) => File('$path:Zone.Identifier').existsSync();

List<String> namesIn(String folder) => [
  for (final entity in Directory(folder).listSync(followLinks: false))
    entity.path.substring(folder.length + 1),
]..sort();

Future<(TransferStack, TransferStack)> stacks({
  PeerRelation senderAtReceiver = PeerRelation.mine,
  WriteBytes? receiverWrites,
  WriteBytes? senderWrites,
  Duration pollHold = const Duration(milliseconds: 200),
  Duration senderConfirm = Limits.transferConfirmTimeout,
  String Function(String base)? receiveChild,
}) async {
  final a = await TransferStack.start(
    name: 'A',
    address: hostA,
    pollHold: pollHold,
    confirmTimeout: senderConfirm,
    writeBytes: senderWrites,
  );
  final b = await TransferStack.start(
    name: 'B',
    address: hostB,
    pollHold: pollHold,
    writeBytes: receiverWrites,
    receiveChild: receiveChild,
  );
  await link(a, b, senderAtReceiver: senderAtReceiver);
  return (a, b);
}

Future<(TransferStack, TransferFace, SendTarget)> faceTarget({
  Duration pollHold = const Duration(milliseconds: 200),
  Duration idleTimeout = Limits.transferIdleTimeout,
}) async {
  final a = await TransferStack.start(
    name: 'A',
    address: hostA,
    pollHold: pollHold,
    idleTimeout: idleTimeout,
  );
  final face = await TransferFace.start();
  await a.trust(face.identity, name: 'Face');
  face.handlers[ApiPaths.transferOffer] = (_) =>
      (200, {'state': 'accepted', 'permit': randomHex(16)});
  return (
    a,
    face,
    a.targetAt(face.address, face.port, fingerprint: face.fingerprint),
  );
}

final class MarkHold {
  MarkHold(TransferStack stack) {
    stack.platform.mark = call;
    addTearDown(open);
  }

  final Completer<void> reached = Completer<void>();
  final Completer<void> _gate = Completer<void>();

  void open() {
    if (!_gate.isCompleted) _gate.complete();
  }

  Future<bool> call(String path) async {
    if (!reached.isCompleted) reached.complete();
    await _gate.future;
    return realFs.markFromInternet(path);
  }
}

Future<void> nothingLeft(TransferStack s) async {
  await eventually(
    () => !Directory(s.tempSub).existsSync(),
    reason: '${s.name} temporary subfolder removed',
  );
  expect(s.incoming, isNull);
}

Future<void> waitsMore(TransferStack s, int n) {
  final target = s.handledOn(ApiPaths.transferWait) + n;
  return eventually(
    () => s.handledOn(ApiPaths.transferWait) >= target,
    reason: '$n more waits at ${s.name}',
  );
}

Future<void> advanceDuringWaits(
  TransferStack sender,
  TransferStack receiver,
  List<Duration> steps,
) async {
  final left = [
    for (final step in steps) ...[step ~/ 2, step ~/ 2],
  ];
  final seen = <(OutgoingPhase?, TransferResultView?)>[];
  receiver.wrappers[ApiPaths.transferWait] = (call, inner) {
    seen.add((sender.outgoing?.phase, sender.lastSent));
    if (left.isNotEmpty) sender.clock.advance(left.removeAt(0));
    return inner(call);
  };
  await eventually(
    () => left.isEmpty,
    limit: scaled(const Duration(seconds: 10)),
    reason: 'every step of ${sender.name} spent in a wait',
  );
  await waitsMore(receiver, 2);
  expect(seen, everyElement((OutgoingPhase.verifying, null)));
}

Future<String> sendData(
  TransferStack a,
  TransferStack b,
  String name,
  List<int> data,
) async {
  final path = await a.sourceFile(name, data);
  expect(await a.send(b, path), SendStart.started);
  return path;
}
