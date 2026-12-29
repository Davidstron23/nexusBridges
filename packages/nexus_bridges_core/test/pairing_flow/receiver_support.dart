import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:nexus_bridges_core/src/identity/identity.dart';
import 'package:nexus_bridges_core/src/pairing_flow/messages.dart';
import 'package:nexus_bridges_core/src/pairing_flow/pairing_flow.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:test/test.dart';

import 'receiver_harness.dart';

final Uint8List rejectedBody = utf8.encode('{"error":"rejected"}');
final Uint8List notFoundBody = utf8.encode('{"error":"not_found"}');
final Uint8List busyBody = utf8.encode('{"error":"busy"}');
final Uint8List pausedBody = utf8.encode('{"error":"paused"}');

late DeviceIdentity r;
late DeviceIdentity otherReceiver;
late DeviceIdentity a;
late DeviceIdentity b;
late DeviceIdentity c;
late DeviceIdentity d;

void prepareReceiverIdentities() {
  r = DeviceIdentity.generate();
  otherReceiver = DeviceIdentity.generate();
  a = DeviceIdentity.generate();
  b = DeviceIdentity.generate();
  c = DeviceIdentity.generate();
  d = DeviceIdentity.generate();
}

Future<ReceiverFixture> receiver({
  Iterable<DeviceIdentity> pairedWith = const [],
  Duration pollHold = const Duration(milliseconds: 200),
  Duration saveTimeout = Limits.pairingMessageTimeout,
  bool twoInterfaces = false,
  bool ticking = true,
  Directory? dataDir,
}) => ReceiverFixture.start(
  identity: r,
  pairedWith: pairedWith,
  pollHold: pollHold,
  saveTimeout: saveTimeout,
  twoInterfaces: twoInterfaces,
  ticking: ticking,
  dataDir: dataDir,
);

void expectRejected(RawReply? reply, {String reason = ''}) {
  expect(reply, isNotNull, reason: reason);
  expect(reply!.status, 403, reason: reason);
  expect(reply.body, rejectedBody, reason: reason);
}

void expectPaused(RawReply? reply, {String reason = ''}) {
  expect(reply, isNotNull, reason: reason);
  expect(reply!.status, 429, reason: reason);
  expect(reply.body, pausedBody, reason: reason);
}

void expectNotFound(RawReply? reply, {String reason = ''}) {
  expect(reply, isNotNull, reason: reason);
  expect(reply!.status, 404, reason: reason);
  expect(reply.body, notFoundBody, reason: reason);
}

void expectState(RawReply? reply, String state, {String reason = ''}) {
  expect(reply, isNotNull, reason: reason);
  expect(reply!.status, 200, reason: reason);
  expect(reply.json, {'state': state}, reason: reason);
}

Future<void> finishWithMismatch(
  ReceiverFixture fixture,
  DeviceIdentity identity, {
  InternetAddress? from,
}) async {
  await fixture.initiator(identity, from: from).begin();
  fixture.coordinator.answerAsReceiver(ReceiverAnswer.mismatch);
  expect(fixture.coordinator.busy, isFalse);
}

Future<void> finishWithPeerCancel(
  ReceiverFixture fixture,
  DeviceIdentity identity, {
  InternetAddress? from,
}) async {
  final initiator = fixture.initiator(identity, from: from);
  await initiator.begin();
  expectState(await initiator.cancel(CancelReason.cancelled), 'cancelled');
}

Future<void> finishWithOwnCancel(
  ReceiverFixture fixture,
  DeviceIdentity identity, {
  InternetAddress? from,
}) async {
  await fixture.initiator(identity, from: from).begin();
  fixture.coordinator.answerAsReceiver(ReceiverAnswer.matches);
  expect(fixture.view!.phase, PairingPhase.waitingPeer);
  fixture.coordinator.cancelAsReceiver();
  expect(fixture.view, isNull);
  expect(fixture.coordinator.busy, isFalse);
}

Future<void> completePairing(
  ReceiverFixture fixture,
  DeviceIdentity identity, {
  InternetAddress? from,
}) async {
  final initiator = fixture.initiator(identity, from: from);
  await initiator.begin();
  fixture.coordinator.answerAsReceiver(ReceiverAnswer.matches);
  expectState(await initiator.confirm(), 'paired');
}
