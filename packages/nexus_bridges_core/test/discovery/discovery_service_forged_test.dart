import 'dart:async';
import 'dart:io';

import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:test/test.dart';

import '../server/api_server_harness.dart' show pairedDeviceOf;
import 'discovery_service_harness.dart';

void main() {
  setUpAll(prepareDiscovery);

  group('C130: the goodbye of a paired device is verified first (RF-52 of '
      'the 002, RF-111, N2)', () {
    test('two forged byes from the address of a live paired device leave it '
        'listed and cost it one presentation; its real bye after closing its '
        'server removes it as soon as the connection is refused (about 2 s '
        'on Windows)', () async {
      final clock = TestClock();
      final peer = await TestPeer.start(bob, address: '127.0.0.2');
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self, clock: clock);
      await s.paired.replaceAll([pairedDeviceOf(bob)]);
      await s.service.syncInterfaces([first]);
      await channel.deliver(hostAt(2), helloOf(peer.info));
      await until(() => s.lists(bob.fingerprint));
      expect(peer.registrations, hasLength(1));
      final emissions = s.emitted.length;

      await channel.deliver(hostAt(2), byeOf(peer.info));
      await until(() => peer.registrations.length == 2);
      clock.advance(oneSecond);
      await channel.deliver(hostAt(2), byeOf(peer.info));
      await settle(() => peer.registrations.length, quiet: oneSecond);

      expect(peer.registrations, hasLength(2));
      expect(s.lists(bob.fingerprint), isTrue);
      expect(s.find(bob.fingerprint)!.address, hostAt(2));
      expect(s.emitted, hasLength(emissions));

      clock.advance(const Duration(seconds: 5));
      final info = peer.info;
      await peer.server.close();
      final watch = Stopwatch()..start();
      await channel.deliver(hostAt(2), byeOf(info));
      await until(
        () => !s.lists(bob.fingerprint),
        limit: const Duration(seconds: 4),
      );
      expect(watch.elapsed, lessThan(Limits.requestTimeout));
      expect(s.emitted.last, isEmpty);
    });

    test('the real bye of a paired device whose port drops the connection '
        'removes it within 1 s', () async {
      final peer = await TestPeer.start(bob, address: '127.0.0.2');
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);
      await s.paired.replaceAll([pairedDeviceOf(bob)]);
      await s.service.syncInterfaces([first]);
      await channel.deliver(hostAt(2), helloOf(peer.info));
      await until(() => s.lists(bob.fingerprint));
      final info = peer.info;
      await peer.server.close();
      final dropping = await ServerSocket.bind(hostAt(2), info.port);
      addTearDown(dropping.close);
      var dropped = 0;
      dropping.listen((socket) {
        dropped++;
        socket.destroy();
      });

      await channel.deliver(hostAt(2), byeOf(info));
      await until(() => !s.lists(bob.fingerprint), limit: oneSecond);
      expect(dropped, 1);
      expect(s.emitted.last, isEmpty);
    });

    test('a forged bye whose own port points elsewhere is checked against the '
        'stored port, never the one in the datagram', () async {
      final clock = TestClock();
      final peer = await TestPeer.start(bob, address: '127.0.0.2');
      final knocks = await Knocks.start([hostAt(2)]);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self, clock: clock);
      await s.paired.replaceAll([pairedDeviceOf(bob)]);
      await s.service.syncInterfaces([first]);
      await channel.deliver(hostAt(2), helloOf(peer.info));
      await until(() => s.lists(bob.fingerprint));

      await channel.deliver(
        hostAt(2),
        byeOf(claimOf(bob.fingerprint, knocks.port, name: 'Forged')),
      );
      await until(() => peer.registrations.length == 2);
      await quietFor();

      expect(knocks.hits, isEmpty);
      expect(s.lists(bob.fingerprint), isTrue);
      expect(s.find(bob.fingerprint)!.info.toJson(), peer.info.toJson());
    });

    test('B-5: a bye that arrives while a name check of the same device is '
        'in flight is not written down as checked, so the next bye is '
        'verified and removes the device', () async {
      final clock = TestClock();
      final peer = await TestPeer.start(
        bob,
        address: '127.0.0.2',
        name: 'Laptop',
      );
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self, clock: clock);
      await s.paired.replaceAll([pairedDeviceOf(bob)]);
      await s.service.syncInterfaces([first]);
      await channel.deliver(hostAt(2), helloOf(peer.info));
      await until(() => s.lists(bob.fingerprint));
      final info = peer.info;
      await peer.server.close();
      final holding = await ServerSocket.bind(hostAt(2), info.port);
      addTearDown(holding.close);
      final held = <Socket>[];
      var accepted = 0;
      holding.listen((socket) {
        accepted++;
        held.add(socket);
      });

      await channel.deliver(
        hostAt(2),
        helloOf(claimOf(bob.fingerprint, info.port, name: 'Renamed')),
      );
      await until(() => accepted == 1);
      await channel.deliver(hostAt(2), byeOf(info));
      await quietFor();
      expect(accepted, 1);
      expect(s.lists(bob.fingerprint), isTrue);

      for (final socket in held) {
        socket.destroy();
      }
      await quietFor();
      await channel.deliver(hostAt(2), byeOf(info));
      await until(() => accepted == 2, limit: oneSecond);
      for (final socket in held) {
        socket.destroy();
      }
      await until(() => !s.lists(bob.fingerprint), limit: oneSecond);
    });

    test('the bye of a device that is not paired removes it at once without '
        'a check, as before', () async {
      final peer = await TestPeer.start(carol, address: '127.0.0.2');
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);
      await s.paired.replaceAll([pairedDeviceOf(bob)]);
      await s.service.syncInterfaces([first]);
      await channel.deliver(hostAt(2), helloOf(peer.info));
      await until(() => s.lists(carol.fingerprint));

      await channel.deliver(hostAt(2), byeOf(peer.info));
      await until(() => !s.lists(carol.fingerprint), limit: oneSecond);
      await quietFor();
      expect(peer.registrations, hasLength(1));
    });
  });

  group('C131: a poisoned cooldown does not hide a paired device (RF-44 of '
      'the 002, SEC-05, N2)', () {
    test('a forged hello with the fingerprint of P and a port that does not '
        'answer fails, and the real hello of P one second later gets P listed '
        'within 2 s', () async {
      final clock = TestClock();
      final peer = await TestPeer.start(bob, address: '127.0.0.2');
      final dead = await Knocks.start([hostAt(2)]);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self, clock: clock);
      await s.paired.replaceAll([pairedDeviceOf(bob)]);
      await s.service.syncInterfaces([first]);

      await channel.deliver(
        hostAt(2),
        helloOf(claimOf(bob.fingerprint, dead.port, name: 'Forged')),
      );
      await until(() => dead.hits['127.0.0.2'] == 1);
      await quietFor();
      expect(s.lists(bob.fingerprint), isFalse);
      expect(peer.registrations, isEmpty);

      clock.advance(oneSecond);
      await channel.deliver(hostAt(2), helloOf(peer.info));
      await until(
        () => s.lists(bob.fingerprint),
        limit: const Duration(seconds: 2),
      );
      expect(s.find(bob.fingerprint)!.info.port, peer.port);
      expect(peer.registrations, hasLength(1));
    });

    test('the same forged hello still cools down an unpaired device for 9 s '
        '(R14 is not relaxed)', () async {
      final clock = TestClock();
      final dead = await Knocks.start([hostAt(2)]);
      final peer = await TestPeer.start(carol, address: '127.0.0.2');
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self, clock: clock);
      await s.service.syncInterfaces([first]);

      await channel.deliver(
        hostAt(2),
        helloOf(claimOf(carol.fingerprint, dead.port)),
      );
      await until(() => dead.hits['127.0.0.2'] == 1);
      await quietFor();
      clock.advance(oneSecond);
      await channel.deliver(hostAt(2), helloOf(peer.info));
      await quietFor(oneSecond);

      expect(s.lists(carol.fingerprint), isFalse);
      expect(peer.registrations, isEmpty);
    });
  });

  group('E805: a forged hello cannot rename a known device (RF-507, S11, '
      'clarify point 5)', () {
    test('a forged hello with the fingerprint and address of a known device '
        'and another name makes one check against the real device, which '
        'answers with its own name, and the name does not change', () async {
      final peer = await TestPeer.start(
        bob,
        address: '127.0.0.2',
        name: 'Laptop',
      );
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first]);
      await channel.deliver(hostAt(2), helloOf(peer.info));
      await until(() => s.lists(bob.fingerprint));
      expect(peer.registrations, hasLength(1));
      final emissions = s.emitted.length;

      await channel.deliver(
        hostAt(2),
        helloOf(claimOf(bob.fingerprint, peer.port, name: 'Forged')),
      );
      await until(() => peer.registrations.length == 2);
      await quietFor();

      expect(peer.registrations, hasLength(2));
      expect(s.find(bob.fingerprint)!.info.name, 'Laptop');
      expect(s.find(bob.fingerprint)!.info.toJson(), peer.info.toJson());
      expect([
        for (final list in s.emitted.skip(emissions))
          for (final device in list) device.info.name,
      ], isNot(contains('Forged')));
    });

    test('a forged hello with another name and a false port is checked '
        'against the known port: the false port gets no connection', () async {
      final peer = await TestPeer.start(
        bob,
        address: '127.0.0.2',
        name: 'Laptop',
      );
      final knocks = await Knocks.start([hostAt(2)]);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first]);
      await channel.deliver(hostAt(2), helloOf(peer.info));
      await until(() => s.lists(bob.fingerprint));

      await channel.deliver(
        hostAt(2),
        helloOf(claimOf(bob.fingerprint, knocks.port, name: 'Forged')),
      );
      await until(() => peer.registrations.length == 2);
      await quietFor();

      expect(knocks.hits, isEmpty);
      expect(s.find(bob.fingerprint)!.info.toJson(), peer.info.toJson());
    });

    test('20 forged hellos with other names in less than 5 s make a single '
        'check', () async {
      final peer = await TestPeer.start(
        bob,
        address: '127.0.0.2',
        name: 'Laptop',
      );
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first]);
      await channel.deliver(hostAt(2), helloOf(peer.info));
      await until(() => s.lists(bob.fingerprint));
      final watch = Stopwatch()..start();

      for (var i = 0; i < 20; i++) {
        await channel.deliver(
          hostAt(2),
          helloOf(claimOf(bob.fingerprint, peer.port, name: 'Forged $i')),
        );
        await Future<void>.delayed(const Duration(milliseconds: 150));
      }
      await quietFor();

      expect(watch.elapsed, lessThan(Limits.renameCheckInterval));
      expect(peer.registrations, hasLength(2));
      expect(s.find(bob.fingerprint)!.info.name, 'Laptop');
    });

    test('forged registers with another name from a known device also make a '
        'single check and keep the name', () async {
      final peer = await TestPeer.start(
        bob,
        address: '127.0.0.2',
        name: 'Laptop',
      );
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first]);
      await channel.deliver(hostAt(2), helloOf(peer.info));
      await until(() => s.lists(bob.fingerprint));

      for (var i = 0; i < 5; i++) {
        s.service.handleRegistration(
          claimOf(bob.fingerprint, peer.port, name: 'Forged $i'),
          hostAt(2),
          first,
        );
      }
      await until(() => peer.registrations.length == 2);
      await quietFor();

      expect(peer.registrations, hasLength(2));
      expect(s.find(bob.fingerprint)!.info.name, 'Laptop');
    });

    test('a real new name arrives after its check, and a second one 5 s later '
        'also through a register', () async {
      final peer = await RenamablePeer.start(
        bob,
        address: '127.0.0.2',
        name: 'Laptop',
      );
      final channel = await TestChannel.open([first]);
      var elapsed = Duration.zero;
      final s = await TestSubject.create(
        channel,
        identity: self,
        monotonic: () => elapsed,
      );
      await s.service.syncInterfaces([first]);
      await channel.deliver(hostAt(2), helloOf(peer.info));
      await until(() => s.lists(bob.fingerprint));

      peer.name = 'Laptop Renamed';
      final watch = Stopwatch()..start();
      await channel.deliver(hostAt(2), helloOf(peer.info));
      await until(() => s.find(bob.fingerprint)?.info.name == 'Laptop Renamed');
      expect(watch.elapsed, lessThan(const Duration(seconds: 5)));

      elapsed += Limits.renameCheckInterval;
      peer.name = 'Laptop Again';
      s.service.handleRegistration(peer.info, hostAt(2), first);
      await until(() => s.find(bob.fingerprint)?.info.name == 'Laptop Again');
      expect(peer.registrations, hasLength(3));
    });

    test('a rename check that fails leaves the entry as it was and does not '
        'cool a paired device down: its goodbye is checked at once without '
        'waiting 9 s', () async {
      final clock = TestClock();
      final peer = await TestPeer.start(
        bob,
        address: '127.0.0.2',
        name: 'Laptop',
      );
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self, clock: clock);
      await s.paired.replaceAll([pairedDeviceOf(bob)]);
      await s.service.syncInterfaces([first]);
      await channel.deliver(hostAt(2), helloOf(peer.info));
      await until(() => s.lists(bob.fingerprint));
      final info = peer.info;
      final before = s.find(bob.fingerprint)!;
      final emissions = s.emitted.length;
      await peer.server.close();
      final dropping = await ServerSocket.bind(hostAt(2), info.port);
      addTearDown(dropping.close);
      var dropped = 0;
      dropping.listen((socket) {
        dropped++;
        socket.destroy();
      });

      await channel.deliver(
        hostAt(2),
        helloOf(claimOf(bob.fingerprint, info.port, name: 'Forged')),
      );
      await until(() => dropped == 1);
      await quietFor();

      final after = s.find(bob.fingerprint)!;
      expect(after.info.toJson(), before.info.toJson());
      expect(after.address, before.address);
      expect(after.interfaceId, before.interfaceId);
      expect(s.emitted, hasLength(emissions));

      await channel.deliver(hostAt(2), byeOf(info));
      await until(() => dropped == 2, limit: oneSecond);
      await until(() => !s.lists(bob.fingerprint), limit: oneSecond);
    });

    test(
      'a rename check that fails does not cool an unpaired device down '
      'either: after its bye, its hello from a new port is listed at once',
      () async {
        final clock = TestClock();
        final peer = await TestPeer.start(
          carol,
          address: '127.0.0.2',
          name: 'Desk',
        );
        final channel = await TestChannel.open([first]);
        final s = await TestSubject.create(
          channel,
          identity: self,
          clock: clock,
        );
        await s.service.syncInterfaces([first]);
        await channel.deliver(hostAt(2), helloOf(peer.info));
        await until(() => s.lists(carol.fingerprint));
        final info = peer.info;
        await peer.server.close();
        final dropping = await ServerSocket.bind(hostAt(2), info.port);
        addTearDown(dropping.close);
        var dropped = 0;
        dropping.listen((socket) {
          dropped++;
          socket.destroy();
        });

        await channel.deliver(
          hostAt(2),
          helloOf(claimOf(carol.fingerprint, info.port, name: 'Forged')),
        );
        await until(() => dropped == 1);
        await quietFor();
        expect(s.find(carol.fingerprint)!.info.name, 'Desk');
        await channel.deliver(hostAt(2), byeOf(info));
        await until(() => !s.lists(carol.fingerprint), limit: oneSecond);

        final back = await TestPeer.start(
          carol,
          address: '127.0.0.2',
          name: 'Desk',
        );
        await channel.deliver(hostAt(2), helloOf(back.info));

        await until(
          () => s.find(carol.fingerprint)?.info.port == back.port,
          limit: const Duration(seconds: 2),
        );
        expect(back.registrations, hasLength(1));
      },
    );
  });
}
