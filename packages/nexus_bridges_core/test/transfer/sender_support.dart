import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:nexus_bridges_core/src/identity/identity.dart';
import 'package:nexus_bridges_core/src/pairing/pairing.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/transfer/transfer.dart';
import 'package:nexus_bridges_core/src/transport/transport.dart';
import 'package:test/test.dart';

import 'transfer_stacks_harness.dart';

Uint8List bytesOf(int length) {
  final data = Uint8List(length);
  for (var i = 0; i < length; i++) {
    data[i] = (i * 31 + 7) & 0xff;
  }
  return data;
}

final RegExp hex32 = RegExp(r'^[0-9a-f]{32}$');

final String rlo = String.fromCharCode(0x202E);

final String replacement = String.fromCharCode(0xFFFD);

Future<(TransferStack, TransferStack)> pairOfStacks({
  PeerRelation senderAtReceiver = PeerRelation.mine,
  bool remembered = true,
  WriteBytes? receiverWrites,
}) async {
  final a = await TransferStack.start(name: 'A', address: hostA);
  final b = await TransferStack.start(
    name: 'B',
    address: hostB,
    remembered: remembered,
    writeBytes: receiverWrites,
  );
  await link(a, b, senderAtReceiver: senderAtReceiver);
  return (a, b);
}

Future<(TransferStack, TransferFace, SendTarget)> stackAndFace() async {
  final a = await TransferStack.start(name: 'A', address: hostA);
  final face = await TransferFace.start();
  await a.trust(face.identity, name: 'Face');
  final target = a.targetAt(
    face.address,
    face.port,
    fingerprint: face.fingerprint,
  );
  return (a, face, target);
}

Completer<T> heldGate<T>(T fallback) {
  final gate = Completer<T>();
  addTearDown(() {
    if (!gate.isCompleted) gate.complete(fallback);
  });
  return gate;
}

Future<HttpsResponse?> rawWait(
  DeviceIdentity from,
  InternetAddress source,
  TransferStack to,
  String transfer,
) => postJson(
  address: to.address,
  port: to.port,
  path: ApiPaths.transferWait,
  json: {'transfer': transfer},
  context: from.clientContext(presentCertificate: true),
  acceptServer: (certificate) =>
      certificateMatches(certificate, to.fingerprint),
  sourceAddress: source,
  timeout: const Duration(seconds: 5),
  maxResponseBytes: Limits.maxTransferBodyBytes,
);
