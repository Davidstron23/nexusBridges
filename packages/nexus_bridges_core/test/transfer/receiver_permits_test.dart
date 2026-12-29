import 'package:nexus_bridges_core/src/identity/identity.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:test/test.dart';

import 'receiver_harness.dart';

String expectAccepted(RawReply? reply) {
  expect(reply, isNotNull);
  expect(reply!.status, 200, reason: reply.text);
  expect(reply.json.keys.toSet(), {'state', 'permit'});
  expect(reply.state, 'accepted');
  final permit = reply.json['permit'] as String;
  expect(permit, matches(hex32));
  return permit;
}

void main() {
  group('E82 RF-157 permits', () {
    test('1000 acceptances give 1000 different permits of 32 hex', () async {
      final laptop = Peer(DeviceIdentity.generate());
      final s = await ReceiverStack.start(
        identity: DeviceIdentity.generate(),
        peers: [laptop],
        configure: (platform) => platform
          ..remembersDisk = true
          ..freeBytesOverride = 1 << 40,
      );
      final context = laptop.identity.clientContext(presentCertificate: true);
      final permits = <String>{};
      for (var i = 0; i < 1000; i++) {
        final permit = expectAccepted(
          await s.postWith(
            context,
            ApiPaths.transferOffer,
            s.offerBody(transfer: newTransferId()),
          ),
        );
        permits.add(permit);
        await eventually(() => s.sid.isNotEmpty, reason: 'permit delivered');
        s.coordinator.cancelIncoming(s.sid);
        await eventually(() => !s.coordinator.busy, reason: 'cancelled');
        s.clock.advance(const Duration(seconds: 1));
      }
      expect(permits, hasLength(1000));
      for (final permit in permits) {
        expect(permit, matches(hex32));
      }
      final joined = s.logs.join('\n');
      for (final permit in permits.take(50)) {
        expect(joined, isNot(contains(permit)));
      }
    }, timeout: const Timeout(Duration(minutes: 5)));
  });
}
