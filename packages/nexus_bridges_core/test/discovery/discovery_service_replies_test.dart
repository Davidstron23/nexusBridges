import 'dart:async';

import 'package:nexus_bridges_core/src/discovery/discovery.dart';
import 'package:nexus_bridges_core/src/network/network.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:test/test.dart';

import '../support/infra.dart';
import '../server/api_server_harness.dart' show loopback, pairedDeviceOf;
import 'discovery_service_harness.dart';

void main() {
  setUpAll(prepareDiscovery);

  group('paired label', () {
    test('paired.changes makes devices emit again with the new label, both '
        'ways', () async {
      final peer = await TestPeer.start(bob);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first]);
      await channel.deliver(loopback, helloOf(peer.info));
      await until(() => s.lists(bob.fingerprint));
      expect(s.emitted.last.single.paired, isFalse);
      final emissions = s.emitted.length;

      await s.paired.replaceAll([pairedDeviceOf(bob)]);
      await until(() => s.emitted.length > emissions);
      expect(s.emitted.last.single.paired, isTrue);
      expect(s.find(bob.fingerprint)!.paired, isTrue);

      await s.paired.replaceAll([]);
      await until(() => s.emitted.length > emissions + 1);
      expect(s.emitted.last.single.paired, isFalse);
      await quietFor();
      expect(s.emitted, hasLength(emissions + 2));
    });
  });

  group('answering the hello of a listed device (v2.11 point 1, RF-45)', () {
    Future<(TestSubject, TestPeer, Neighbour)> listedAt2({
      TestClock? clock,
    }) async {
      final peer = await TestPeer.start(bob, address: '127.0.0.2');
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self, clock: clock);
      await s.service.syncInterfaces([first]);
      await until(() => channel.of(self.fingerprint).length == 1);
      final neighbour = await Neighbour.bind(channel, hostAt(2));
      await neighbour.say(helloOf(peer.info));
      await until(() => s.lists(bob.fingerprint));
      await quietFor();
      return (s, peer, neighbour);
    }

    test('the answer interval is half the announce interval, 5 s', () {
      expect(Limits.announceInterval ~/ 2, const Duration(seconds: 5));
    });

    test('with the real 10 s interval, a service that pauses its interface '
        'and brings it back sees the other again within 1 s, because the '
        'other answers its hello at once', () async {
      final clock = TestClock();
      final channel = await TestChannel.open([first]);
      final a = await TestSubject.create(
        channel,
        identity: alice,
        clock: clock,
        announceInterval: Limits.announceInterval,
        serverOn: first,
      );
      final b = await TestSubject.create(
        channel,
        identity: bob,
        clock: clock,
        announceInterval: Limits.announceInterval,
        serverOn: first,
      );
      await a.service.syncInterfaces([first]);
      await b.service.syncInterfaces([first]);
      await until(() => a.lists(bob.fingerprint) && b.lists(alice.fingerprint));
      await settle(() => a.registered + b.registered, quiet: silence);

      await a.service.syncInterfaces([]);
      expect(a.service.current, isEmpty);
      expect(b.lists(alice.fingerprint), isTrue);
      final before = channel.received.length;
      final watch = Stopwatch()..start();

      await a.service.syncInterfaces([first]);
      await until(() => a.lists(bob.fingerprint), limit: oneSecond);

      expect(watch.elapsed, lessThan(oneSecond));
      await quietFor();
      expect(
        channel.of(bob.fingerprint, kind: AnnouncementKind.hello, skip: before),
        hasLength(1),
      );
      expect(a.find(bob.fingerprint)!.address, loopback);
      expect(a.find(bob.fingerprint)!.info.toJson(), b.selfInfo().toJson());
      expect(b.lists(alice.fingerprint), isTrue);
    });

    test('the answer is one hello with selfInfo sent only to the IP that '
        'announced, not to the group, and the first hello of a device that '
        'was not listed gets a check instead of an answer', () async {
      final (s, peer, neighbour) = await listedAt2();
      expect(neighbour.answersFrom(self.fingerprint), isEmpty);
      expect(peer.registrations, hasLength(1));
      final own = neighbour.channel.of(self.fingerprint).length;

      await neighbour.say(helloOf(peer.info));
      await until(
        () => neighbour.answersFrom(self.fingerprint).isNotEmpty,
        limit: oneSecond,
      );
      await quietFor();

      final answers = neighbour.answersFrom(self.fingerprint);
      expect(answers, hasLength(1));
      expect(answers.single.kind, AnnouncementKind.hello);
      expect(answers.single.encode(), helloOf(s.selfInfo()).encode());
      expect(neighbour.channel.of(self.fingerprint), hasLength(own));
      expect(peer.registrations, hasLength(1));
      expect(s.find(bob.fingerprint)!.address, hostAt(2));
    });

    test('with the injected clock, two hellos 1 s apart get one answer, a '
        'third at 4.999 s gets none, and one at 5 s gets another', () async {
      final clock = TestClock();
      final (s, peer, neighbour) = await listedAt2(clock: clock);

      await neighbour.say(helloOf(peer.info));
      await until(
        () => neighbour.answersFrom(self.fingerprint).length == 1,
        limit: oneSecond,
      );

      clock.advance(oneSecond);
      await neighbour.say(helloOf(peer.info));
      await quietFor();
      expect(neighbour.answersFrom(self.fingerprint), hasLength(1));

      clock.advance(const Duration(seconds: 3, milliseconds: 999));
      await neighbour.say(helloOf(peer.info));
      await quietFor();
      expect(neighbour.answersFrom(self.fingerprint), hasLength(1));

      clock.advance(const Duration(milliseconds: 1));
      await neighbour.say(helloOf(peer.info));
      await until(
        () => neighbour.answersFrom(self.fingerprint).length == 2,
        limit: oneSecond,
      );
      await quietFor();
      expect(neighbour.answersFrom(self.fingerprint), hasLength(2));
      expect(s.lists(bob.fingerprint), isTrue);
      expect(peer.registrations, hasLength(1));
    });

    test('the limit counts per fingerprint: another listed device at another '
        'IP gets its own answer right after', () async {
      final clock = TestClock();
      final (s, peer, neighbour) = await listedAt2(clock: clock);
      final other = await TestPeer.start(carol, address: '127.0.0.3');
      final third = await Neighbour.bind(neighbour.channel, hostAt(3));
      await third.say(helloOf(other.info));
      await until(() => s.lists(carol.fingerprint));
      await quietFor();
      expect(third.answersFrom(self.fingerprint), isEmpty);

      await neighbour.say(helloOf(peer.info));
      await until(
        () => neighbour.answersFrom(self.fingerprint).length == 1,
        limit: oneSecond,
      );
      await third.say(helloOf(other.info));
      await until(
        () => third.answersFrom(self.fingerprint).length == 1,
        limit: oneSecond,
      );
      await quietFor();

      expect(neighbour.answersFrom(self.fingerprint), hasLength(1));
      expect(third.answersFrom(self.fingerprint), hasLength(1));
    });

    test('a bye from the listed device gets no answer', () async {
      final (s, peer, neighbour) = await listedAt2();

      await neighbour.say(byeOf(peer.info));
      await until(() => !s.lists(bob.fingerprint), limit: oneSecond);
      await quietFor();

      expect(neighbour.answersFrom(self.fingerprint), isEmpty);
    });

    test('a presentation of the listed device through handleRegistration '
        'gets no answer and no new check', () async {
      final (s, peer, neighbour) = await listedAt2();

      s.service.handleRegistration(peer.info, hostAt(2), first);
      await quietFor();

      expect(neighbour.answersFrom(self.fingerprint), isEmpty);
      expect(peer.registrations, hasLength(1));
      expect(s.lists(bob.fingerprint), isTrue);
    });

    test('after stop a hello of the listed device gets no answer', () async {
      final (s, peer, neighbour) = await listedAt2();

      await s.service.stop(sayGoodbye: false);
      await neighbour.say(helloOf(peer.info));
      await quietFor();

      expect(neighbour.answersFrom(self.fingerprint), isEmpty);
      expect(peer.registrations, hasLength(1));
    });

    test('a hello through an interface that is no longer active gets no '
        'answer and no check', () async {
      final (s, peer, neighbour) = await listedAt2();

      await s.service.syncInterfaces([]);
      await neighbour.say(helloOf(peer.info));
      await quietFor();

      expect(neighbour.answersFrom(self.fingerprint), isEmpty);
      expect(peer.registrations, hasLength(1));
      expect(s.service.current, isEmpty);
    });
  });

  group('an interface that changes its mask (v2.11 point 7)', () {
    ActiveInterface masked(int prefixLength) => ActiveInterface(
      id: 'loopback#mask',
      adapterId: 'loopback',
      friendlyName: loopbackName,
      subnet: Ipv4Subnet(hostAt(21), prefixLength),
    );

    test('the same interface id with another mask sends no new hello, keeps '
        'its devices, and the next rescan tries the hosts of the new '
        'subnet', () async {
      final wide = masked(24);
      final narrow = masked(29);
      final knocks = await Knocks.start([
        for (var n = 1; n <= 254; n++) hostAt(n),
      ]);
      final peer = await TestPeer.start(bob, address: '127.0.0.18');
      final channel = await TestChannel.open([wide]);
      final s = await TestSubject.create(
        channel,
        identity: self,
        scanner: (verifier) =>
            SubnetScanner(verifier: verifier, port: knocks.port),
      );
      await s.service.syncInterfaces([wide]);
      await until(() => channel.of(self.fingerprint).length == 1);
      await channel.deliver(hostAt(18), helloOf(peer.info));
      await until(() => s.lists(bob.fingerprint));

      await s.service.rescan().timeout(const Duration(seconds: 20));
      expect(knocks.hits, hasLength(253));
      expect(knocks.hits.keys, isNot(contains('127.0.0.21')));
      knocks.hits.clear();
      final emissions = s.emitted.length;

      await s.service.syncInterfaces([narrow]);
      await quietFor();

      expect(channel.of(self.fingerprint), hasLength(1));
      expect(s.find(bob.fingerprint)?.interfaceId, wide.id);
      expect(s.emitted, hasLength(emissions));

      await s.service.rescan().timeout(scaled(eventLimit));

      expect(
        knocks.hits.keys,
        unorderedEquals([
          for (var n = 16; n <= 23; n++)
            if (n != 21) '127.0.0.$n',
        ]),
      );
      expect(knocks.hits.values, everyElement(1));
      expect(s.lists(bob.fingerprint), isTrue);
    });
  });

  group('presentNow (S11 point 6, RF-507)', () {
    test(
      'presents itself at once to every listed device, also one that only '
      'presented itself and never sent a hello, with the current selfInfo',
      () async {
        final peer = await TestPeer.start(
          bob,
          address: '127.0.0.2',
          name: 'Laptop',
        );
        final other = await TestPeer.start(
          carol,
          address: '127.0.0.3',
          name: 'Desk',
        );
        final channel = await TestChannel.open([first]);
        final s = await TestSubject.create(channel, identity: self);
        await s.service.syncInterfaces([first]);
        await channel.deliver(hostAt(2), helloOf(peer.info));
        s.service.handleRegistration(other.info, hostAt(3), first);
        await until(
          () => s.lists(bob.fingerprint) && s.lists(carol.fingerprint),
        );
        expect(peer.registrations, hasLength(1));
        expect(other.registrations, hasLength(1));

        s.service.presentNow();
        await until(
          () =>
              peer.registrations.length == 2 && other.registrations.length == 2,
        );

        expect(peer.registrations.last.$1.toJson(), s.selfInfo().toJson());
        expect(other.registrations.last.$1.toJson(), s.selfInfo().toJson());
        expect(s.lists(bob.fingerprint), isTrue);
        expect(s.lists(carol.fingerprint), isTrue);
      },
    );

    test('does nothing without devices, nor after stop', () async {
      final peer = await TestPeer.start(
        bob,
        address: '127.0.0.2',
        name: 'Laptop',
      );
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first]);

      s.service.presentNow();
      await quietFor();
      expect(peer.registrations, isEmpty);

      await channel.deliver(hostAt(2), helloOf(peer.info));
      await until(() => s.lists(bob.fingerprint));
      await s.service.stop(sayGoodbye: false);
      s.service.presentNow();
      await quietFor();
      expect(peer.registrations, hasLength(1));
    });
  });

  group('sayGoodbye (S5, RF-534)', () {
    test('one bye goes out through each named interface that is still '
        'active, carrying selfInfo; an unknown id sends nothing', () async {
      final channel = await TestChannel.open([first, second]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first, second]);
      await quietFor();
      final before = channel.received.length;

      s.service.sayGoodbye({second.id, 'unknown#127.0.0.9'});
      await until(
        () => channel
            .of(self.fingerprint, kind: AnnouncementKind.bye, skip: before)
            .isNotEmpty,
      );
      await quietFor();

      final byes = channel.of(
        self.fingerprint,
        kind: AnnouncementKind.bye,
        skip: before,
      );
      expect(byes, hasLength(1));
      expect(byes.single.$1.info.toJson(), s.selfInfo().toJson());

      final again = channel.received.length;
      s.service.sayGoodbye({first.id, second.id});
      await until(
        () =>
            channel
                .of(self.fingerprint, kind: AnnouncementKind.bye, skip: again)
                .length >=
            2,
      );
      await quietFor();
      expect(
        channel.of(self.fingerprint, kind: AnnouncementKind.bye, skip: again),
        hasLength(2),
      );
      expect(s.service.current, isEmpty);
    });

    test('after stop it sends nothing', () async {
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first]);
      await s.service.stop(sayGoodbye: false);
      await quietFor();
      final before = channel.received.length;

      s.service.sayGoodbye({first.id});
      await quietFor();

      expect(
        channel.of(self.fingerprint, kind: AnnouncementKind.bye, skip: before),
        isEmpty,
      );
    });
  });
}
