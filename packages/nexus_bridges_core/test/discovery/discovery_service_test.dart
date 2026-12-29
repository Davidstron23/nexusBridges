import 'package:nexus_bridges_core/src/discovery/discovery.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:test/test.dart';

import '../support/infra.dart';
import '../server/api_server_harness.dart' show loopback;
import 'discovery_service_harness.dart';

void main() {
  setUpAll(prepareDiscovery);

  group('own announcements (RF-39, RF-20, RF-16, RF-22)', () {
    test('with an interval of 50 ms the own hello goes out again and again '
        'through the active interface, carries selfInfo, and the service '
        'never lists itself (RF-46)', () async {
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(
        channel,
        identity: self,
        announceInterval: fastInterval,
      );

      await s.service.syncInterfaces([first]);
      await until(() => channel.of(self.fingerprint).length >= 5);
      await quietFor();

      final own = channel.of(self.fingerprint);
      expect(own.length, greaterThanOrEqualTo(5));
      for (final (announcement, from, via) in own) {
        expect(announcement.kind, AnnouncementKind.hello);
        expect(announcement.encode(), helloOf(s.selfInfo()).encode());
        expect(from, loopback);
        expect(via, same(first));
      }
      expect(s.service.current, isEmpty);
      expect(s.emitted, isEmpty);
    });

    test('activating an interface sends one hello at once, without waiting '
        'for the interval, and activating it again sends nothing '
        '(RF-20)', () async {
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);

      await s.service.syncInterfaces([first]);
      await until(
        () => channel.of(self.fingerprint).isNotEmpty,
        limit: oneSecond,
      );
      await s.service.syncInterfaces([first]);
      await quietFor();

      expect(channel.of(self.fingerprint), hasLength(1));
    });

    test('without active interfaces neither the timer nor announceNow send '
        'anything, and the timer starts once one is active', () async {
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(
        channel,
        identity: self,
        announceInterval: fastInterval,
      );

      s.service.announceNow();
      await quietFor();
      expect(channel.of(self.fingerprint), isEmpty);

      await s.service.syncInterfaces([first]);
      await until(() => channel.of(self.fingerprint).length >= 3);
    });

    test('an interface that leaves is no longer announced (RF-16)', () async {
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(
        channel,
        identity: self,
        announceInterval: fastInterval,
      );
      await s.service.syncInterfaces([first]);
      await until(() => channel.of(self.fingerprint).length >= 2);

      await s.service.syncInterfaces([]);
      await quietFor(const Duration(milliseconds: 150));
      final sent = channel.of(self.fingerprint).length;
      await quietFor();

      expect(channel.of(self.fingerprint), hasLength(sent));
    });

    test('announceNow sends one hello per active interface right away, all '
        'with origin 127.0.0.1 (RF-22)', () async {
      final channel = await TestChannel.open([first, second]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first, second]);
      await until(() => channel.of(self.fingerprint).length == 2);
      await quietFor();
      expect(channel.of(self.fingerprint), hasLength(2));

      s.service.announceNow();
      await until(() => channel.of(self.fingerprint).length >= 4);
      await quietFor();

      final own = channel.of(self.fingerprint);
      expect(own, hasLength(4));
      expect(own.map((e) => e.$1.kind), everyElement(AnnouncementKind.hello));
      expect(own.map((e) => e.$2), everyElement(loopback));
    });
  });

  group('two services on one real channel (RF-45)', () {
    test('each one sees the other within 5 s and never itself', () async {
      final channel = await TestChannel.open([first]);
      final a = await TestSubject.create(
        channel,
        identity: alice,
        announceInterval: Limits.announceInterval,
        serverOn: first,
      );
      final b = await TestSubject.create(
        channel,
        identity: bob,
        announceInterval: Limits.announceInterval,
        serverOn: first,
      );
      final watch = Stopwatch()..start();

      await a.service.syncInterfaces([first]);
      await b.service.syncInterfaces([first]);
      await until(() => a.lists(bob.fingerprint) && b.lists(alice.fingerprint));

      expect(watch.elapsed, lessThan(eventLimit));
      expect(a.service.current.map((d) => d.info.fingerprint), [
        bob.fingerprint,
      ]);
      expect(b.service.current.map((d) => d.info.fingerprint), [
        alice.fingerprint,
      ]);
      expect(a.find(bob.fingerprint)!.info.toJson(), b.selfInfo().toJson());
      expect(b.find(alice.fingerprint)!.info.toJson(), a.selfInfo().toJson());
      expect(a.find(bob.fingerprint)!.address, loopback);
      expect(a.find(bob.fingerprint)!.interfaceId, first.id);
      expect(a.emitted.last.single.info.fingerprint, bob.fingerprint);
      expect(b.emitted.last.single.info.fingerprint, alice.fingerprint);
    });
  });

  group('presenting to an announced device (RF-41, RF-42, RF-43)', () {
    test('a hello from another device makes the service present itself to '
        'it and list it once its fingerprint is confirmed', () async {
      final peer = await TestPeer.start(bob);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first]);

      await channel.deliver(loopback, helloOf(peer.info));
      await until(() => s.lists(bob.fingerprint));

      final device = s.find(bob.fingerprint)!;
      expect(device.info.toJson(), peer.info.toJson());
      expect(device.address, loopback);
      expect(device.interfaceId, first.id);
      expect(device.paired, isFalse);
      expect(peer.registrations, hasLength(1));
      expect(peer.registrations.single.$1.toJson(), s.selfInfo().toJson());
      expect(s.emitted.last.single.info.fingerprint, bob.fingerprint);
    });

    test('a hello with the fingerprint of one device that points to a '
        'server with another identity never enters, and that server never '
        'receives the presentation (SEC-05)', () async {
      final peer = await TestPeer.start(alice);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first]);

      await channel.deliver(
        loopback,
        helloOf(claimOf(bob.fingerprint, peer.port)),
      );
      await channel.deliver(loopback, helloOf(peer.info));
      await until(() => s.lists(alice.fingerprint));
      await quietFor();

      expect(s.lists(bob.fingerprint), isFalse);
      expect(s.service.current.map((d) => d.info.fingerprint), [
        alice.fingerprint,
      ]);
      expect(peer.registrations, hasLength(1));
    });

    test('a hello that arrives through an interface that is not active in '
        'the service is ignored (RF-18)', () async {
      final peer = await TestPeer.start(bob);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);

      await channel.deliver(loopback, helloOf(peer.info));
      await quietFor();
      expect(peer.registrations, isEmpty);
      expect(s.lists(bob.fingerprint), isFalse);

      await s.service.syncInterfaces([first]);
      await channel.deliver(loopback, helloOf(peer.info));
      await until(() => s.lists(bob.fingerprint));
    });
  });

  group('failed presentations (RF-44)', () {
    test('a hello for a port without a server does not enter; once the '
        'server is up, a hello within the 9 s wait is not even tried and one '
        'after it enters', () async {
      final clock = TestClock();
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self, clock: clock);
      await s.service.syncInterfaces([first]);
      final port = await freeTcpPort();

      await channel.deliver(loopback, helloOf(claimOf(bob.fingerprint, port)));
      final refused = await DeviceVerifier(identity: self).register(
        address: loopback,
        port: port,
        expectedFingerprint: bob.fingerprint,
        self: s.selfInfo(),
      );
      expect(refused, isNull);
      await quietFor();
      expect(s.lists(bob.fingerprint), isFalse);
      expect(s.emitted, isEmpty);

      final peer = await TestPeer.start(bob, port: port);
      clock.advance(const Duration(seconds: 8));
      await channel.deliver(loopback, helloOf(peer.info));
      await quietFor(oneSecond);
      expect(peer.registrations, isEmpty);
      expect(s.lists(bob.fingerprint), isFalse);

      clock.advance(const Duration(seconds: 1, milliseconds: 1));
      await channel.deliver(loopback, helloOf(peer.info));
      await until(() => s.lists(bob.fingerprint));
      expect(s.find(bob.fingerprint)!.info.port, port);
      expect(peer.registrations, hasLength(1));
    });
  });

  group('a known device at another address (RF-48)', () {
    test('a hello from 127.0.0.2 moves the device only when a server there '
        'proves its fingerprint', () async {
      final clock = TestClock();
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self, clock: clock);
      await s.service.syncInterfaces([first]);
      final original = await TestPeer.start(bob);
      await channel.deliver(loopback, helloOf(original.info));
      await until(() => s.lists(bob.fingerprint));

      final impostor = await TestPeer.start(carol, address: '127.0.0.2');
      final emissions = s.emitted.length;
      await channel.deliver(
        hostAt(2),
        helloOf(claimOf(bob.fingerprint, impostor.port, name: 'Moved')),
      );
      await quietFor(oneSecond);

      expect(s.find(bob.fingerprint)!.address, loopback);
      expect(s.find(bob.fingerprint)!.info.toJson(), original.info.toJson());
      expect(s.emitted, hasLength(emissions));
      expect(impostor.registrations, isEmpty);

      final moved = await TestPeer.start(
        bob,
        address: '127.0.0.2',
        name: 'Bob moved',
      );
      clock.advance(failureCooldown + oneSecond);
      await channel.deliver(hostAt(2), helloOf(moved.info));
      await until(
        () => s.find(bob.fingerprint)?.address.address == '127.0.0.2',
      );

      final device = s.find(bob.fingerprint)!;
      expect(device.info.toJson(), moved.info.toJson());
      expect(device.interfaceId, first.id);
      expect(s.service.current, hasLength(1));
      expect(moved.registrations.single.$1.toJson(), s.selfInfo().toJson());
      expect(s.emitted.last.single.address, hostAt(2));
    });
  });

  group('goodbyes (RF-51, RF-52)', () {
    test('stop(sayGoodbye: true) with two active interfaces of the loopback '
        'adapter sends 2 byes from 127.0.0.1, the other service drops the '
        'device within 1 s, and the channel keeps working', () async {
      final channel = await TestChannel.open([first, second]);
      final a = await TestSubject.create(
        channel,
        identity: alice,
        serverOn: first,
      );
      final b = await TestSubject.create(
        channel,
        identity: bob,
        serverOn: first,
      );
      await a.service.syncInterfaces([first, second]);
      await b.service.syncInterfaces([first, second]);
      await until(() => b.lists(alice.fingerprint) && a.lists(bob.fingerprint));
      await settle(() => a.registered + b.registered, quiet: silence);
      final before = channel.received.length;

      await a.service.stop(sayGoodbye: true);
      await a.server!.close();
      await until(() => !b.lists(alice.fingerprint), limit: oneSecond);
      await until(
        () =>
            channel
                .of(alice.fingerprint, kind: AnnouncementKind.bye, skip: before)
                .length >=
            2,
      );
      await quietFor();

      final byes = channel.of(
        alice.fingerprint,
        kind: AnnouncementKind.bye,
        skip: before,
      );
      expect(byes, hasLength(2));
      expect(byes.map((e) => e.$2), everyElement(loopback));
      expect(b.emitted.last, isEmpty);
      expect(b.service.current, isEmpty);

      b.service.announceNow();
      await until(
        () => channel
            .of(bob.fingerprint, kind: AnnouncementKind.hello, skip: before)
            .isNotEmpty,
      );
    });

    test('a false bye from 127.0.0.2 for a device that is at 127.0.0.1 '
        'leaves it listed, and a real bye from 127.0.0.1 removes it within '
        '1 s (R17)', () async {
      final peer = await TestPeer.start(bob);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first]);
      await channel.deliver(loopback, helloOf(peer.info));
      await until(() => s.lists(bob.fingerprint));
      final emissions = s.emitted.length;

      await channel.deliver(hostAt(2), byeOf(peer.info));
      await quietFor();
      expect(s.lists(bob.fingerprint), isTrue);
      expect(s.emitted, hasLength(emissions));

      await channel.deliver(loopback, byeOf(peer.info));
      await until(() => !s.lists(bob.fingerprint), limit: oneSecond);
      expect(s.emitted.last, isEmpty);
    });
  });

  group('expiry (RF-53)', () {
    test('a device without news for 29 s stays, and past 30 s it is gone '
        'at the next tick', () async {
      final clock = TestClock();
      final peer = await TestPeer.start(bob);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(
        channel,
        identity: self,
        clock: clock,
        expireInterval: fastInterval,
      );
      await s.service.syncInterfaces([first]);
      await channel.deliver(loopback, helloOf(peer.info));
      await until(() => s.lists(bob.fingerprint));

      clock.advance(const Duration(seconds: 29));
      await quietFor();
      expect(s.lists(bob.fingerprint), isTrue);

      clock.advance(const Duration(seconds: 2));
      await until(() => !s.lists(bob.fingerprint), limit: oneSecond);
      expect(s.emitted.last, isEmpty);
    });

    test('a hello from the current address refreshes the device without '
        'verifying it again and without emitting', () async {
      final clock = TestClock();
      final peer = await TestPeer.start(bob);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(
        channel,
        identity: self,
        clock: clock,
        expireInterval: fastInterval,
      );
      await s.service.syncInterfaces([first]);
      await channel.deliver(loopback, helloOf(peer.info));
      await until(() => s.lists(bob.fingerprint));
      final emissions = s.emitted.length;

      clock.advance(const Duration(seconds: 20));
      await channel.deliver(loopback, helloOf(peer.info));
      await quietFor();
      expect(s.emitted, hasLength(emissions));
      expect(peer.registrations, hasLength(1));

      clock.advance(const Duration(seconds: 20));
      await quietFor();
      expect(s.lists(bob.fingerprint), isTrue);

      clock.advance(const Duration(seconds: 11));
      await until(() => !s.lists(bob.fingerprint), limit: oneSecond);
    });
  });

  group('manual search (RF-54)', () {
    test('rescan with hosts at 127.0.0.1 adds the device it finds and only '
        'asks for the active interfaces', () async {
      final peer = await TestPeer.start(bob);
      final channel = await TestChannel.open([first, second]);
      final asked = <String>[];
      final s = await TestSubject.create(
        channel,
        identity: self,
        scanner: (verifier) => SubnetScanner(
          verifier: verifier,
          port: peer.port,
          hostsOf: (iface) {
            asked.add(iface.id);
            return [loopback];
          },
        ),
      );
      await s.service.syncInterfaces([first]);

      await s.service.rescan().timeout(scaled(eventLimit));

      expect(asked, [first.id]);
      final device = s.find(bob.fingerprint)!;
      expect(device.info.toJson(), peer.info.toJson());
      expect(device.address, loopback);
      expect(device.interfaceId, first.id);
      expect(peer.registrations.single.$1.toJson(), s.selfInfo().toJson());
      expect(s.emitted.last.single.info.fingerprint, bob.fingerprint);
    });

    test('a host with the own fingerprint is not listed', () async {
      final farm = await TestFarm.start([
        TestEndpoint.honest(30, self),
        TestEndpoint.honest(31, bob),
      ]);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(
        channel,
        identity: self,
        scanner: (verifier) => SubnetScanner(
          verifier: verifier,
          port: farm.port,
          hostsOf: (_) => [hostAt(30), hostAt(31)],
        ),
      );
      await s.service.syncInterfaces([first]);

      await s.service.rescan().timeout(scaled(eventLimit));

      expect(farm.totalAt(30), 1);
      expect(s.service.current.map((d) => d.info.fingerprint), [
        bob.fingerprint,
      ]);
    });

    test('rescan without active interfaces tries nothing and ends', () async {
      final farm = await TestFarm.start([TestEndpoint.honest(31, bob)]);
      final channel = await TestChannel.open([first]);
      final asked = <String>[];
      final s = await TestSubject.create(
        channel,
        identity: self,
        scanner: (verifier) => SubnetScanner(
          verifier: verifier,
          port: farm.port,
          hostsOf: (iface) {
            asked.add(iface.id);
            return [hostAt(31)];
          },
        ),
      );

      await s.service.rescan().timeout(oneSecond);
      await quietFor();

      expect(asked, isEmpty);
      expect(farm.total, 0);
      expect(s.service.current, isEmpty);
    });
  });

  group('presentations received (v2.7 point 3)', () {
    test('a correct presentation enters once the service has checked the '
        'fingerprint at the caller', () async {
      final peer = await TestPeer.start(bob);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first]);

      s.service.handleRegistration(peer.info, loopback, first);
      await until(() => s.lists(bob.fingerprint));

      final device = s.find(bob.fingerprint)!;
      expect(device.address, loopback);
      expect(device.interfaceId, first.id);
      expect(device.info.toJson(), peer.info.toJson());
      expect(peer.registrations.single.$1.toJson(), s.selfInfo().toJson());
    });

    test('a caller that declares the fingerprint of another device never '
        'enters', () async {
      final peer = await TestPeer.start(alice);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first]);

      s.service.handleRegistration(
        claimOf(bob.fingerprint, peer.port),
        loopback,
        first,
      );
      s.service.handleRegistration(peer.info, loopback, first);
      await until(() => s.lists(alice.fingerprint));
      await quietFor();

      expect(s.lists(bob.fingerprint), isFalse);
      expect(peer.registrations, hasLength(1));
    });

    test('a caller with the own fingerprint is ignored without connecting '
        'to it', () async {
      final farm = await TestFarm.start([TestEndpoint.silent(3)]);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first]);

      s.service.handleRegistration(
        claimOf(self.fingerprint, farm.port),
        hostAt(3),
        first,
      );
      await quietFor();
      expect(farm.total, 0);

      s.service.handleRegistration(
        inventedInfo(1, farm.port),
        hostAt(3),
        first,
      );
      await until(() => farm.total == 1);
      expect(s.service.current, isEmpty);
    });

    test('a presentation through an interface that is not active is '
        'ignored', () async {
      final farm = await TestFarm.start([TestEndpoint.silent(3)]);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first]);

      s.service.handleRegistration(
        inventedInfo(1, farm.port),
        hostAt(3),
        second,
      );
      await quietFor();
      expect(farm.total, 0);

      s.service.handleRegistration(
        inventedInfo(1, farm.port),
        hostAt(3),
        first,
      );
      await until(() => farm.total == 1);
    });

    test('end to end: a device that presents itself to the real server of '
        'the service is listed after the service checks it back', () async {
      final peer = await TestPeer.start(carol);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(
        channel,
        identity: self,
        serverOn: first,
      );
      await s.service.syncInterfaces([first]);

      final answer = await DeviceVerifier(identity: carol).register(
        address: loopback,
        port: s.server!.boundPort!,
        expectedFingerprint: self.fingerprint,
        self: peer.info,
      );
      await until(() => s.lists(carol.fingerprint));

      expect(answer?.toJson(), s.selfInfo().toJson());
      expect(s.find(carol.fingerprint)!.info.toJson(), peer.info.toJson());
      expect(peer.registrations.single.$1.toJson(), s.selfInfo().toJson());
    });
  });
}
