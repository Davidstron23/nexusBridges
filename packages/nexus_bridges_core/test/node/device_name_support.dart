import 'dart:async';
import 'dart:io';

import 'package:nexus_bridges_core/src/node/node.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart'
    show AnnouncementKind;
import 'package:test/test.dart';

import 'two_nodes_harness.dart';

const Duration fiveSeconds = Duration(seconds: 5);
const Duration _evidenceLimit = Duration(seconds: 15);

String? nameIn(TestNode viewer, TestNode other) =>
    viewer.entryOf(other.fingerprint)?.displayName;

String? _discoveredName(TestNode viewer, TestNode other) {
  for (final device in viewer.state.devices) {
    if (device.info.fingerprint == other.fingerprint) return device.info.name;
  }
  return null;
}

bool showsName(TestNode viewer, TestNode other, String name) =>
    nameIn(viewer, other) == name && _discoveredName(viewer, other) == name;

Future<Duration> timeUntil(
  bool Function() condition, {
  required Stopwatch since,
  Duration limit = _evidenceLimit,
  required String reason,
}) async {
  while (!condition()) {
    if (since.elapsed > limit) {
      fail('$reason: not seen within ${since.elapsed}');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  return since.elapsed;
}

Future<void> relayHellos(TestNode from, TestNode to) async {
  final socket = await RawDatagramSocket.bind(
    from.address,
    0,
    reuseAddress: false,
  );
  addTearDown(socket.close);
  final subscription = from.channel!.incoming.listen((event) {
    final (announcement, _, _) = event;
    if (announcement.info.fingerprint != from.fingerprint ||
        announcement.kind != AnnouncementKind.hello) {
      return;
    }
    socket.send(announcement.encode(), to.address, to.udpPort);
  });
  addTearDown(subscription.cancel);
}

Future<DeviceNameResult> rename(TestNode node, String? name) =>
    node.inZone(() => node.node.setDeviceName(name));
