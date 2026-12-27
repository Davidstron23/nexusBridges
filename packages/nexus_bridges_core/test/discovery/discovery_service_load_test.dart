import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:nexus_bridges_core/src/discovery/discovery.dart';
import 'package:nexus_bridges_core/src/identity/identity.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:test/test.dart';

import '../support/infra.dart';
import '../server/api_server_harness.dart' show loopback, pairedDeviceOf;
import 'discovery_service_harness.dart';

void main() {
  setUpAll(prepareDiscovery);

  group('flood of invented announcements (RF-57, RF-58, R14, R17)', () {
    test('100 invented hellos from 10 IP never run more than 8 checks at '
        'once nor 2 per IP, nor queue more than 64, and a paired device '
        'already listed stays visible', () async {
      final sources = [for (var n = 2; n <= 11; n++) n];
      final farm = await TestFarm.start([
        for (final n in sources) TestEndpoint.silent(n),
      ]);
      final peer = await TestPeer.start(carol);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);
      await s.paired.replaceAll([pairedDeviceOf(carol)]);
      await s.service.syncInterfaces([first]);
      await channel.deliver(loopback, helloOf(peer.info));
      await until(() => s.lists(carol.fingerprint));

      for (var i = 0; i < 100; i++) {
        await channel.inject(
          hostAt(sources[i % sources.length]),
          helloOf(inventedInfo(1000 + i, farm.port)),
        );
      }
      await until(
        () => channel.countFrom({for (final n in sources) '127.0.0.$n'}) >= 100,
      );
      await settle(() => farm.total);

      expect(farm.open, greaterThan(0));
      expect(farm.maxOpen, lessThanOrEqualTo(8));
      expect(farm.maxOpenAt.values, everyElement(lessThanOrEqualTo(2)));

      await farm.drain();

      expect(farm.total, lessThanOrEqualTo(8 + 64));
      expect(farm.maxOpen, lessThanOrEqualTo(8));
      expect(farm.maxOpenAt.values, everyElement(lessThanOrEqualTo(2)));
      expect(s.find(carol.fingerprint)?.paired, isTrue);
      expect(s.unpaired, 0);
      expect(s.logs.join('\n'), isNot(contains('PRIVATE KEY')));
    });

    test('with the normal lane full, including a false hello with the '
        'fingerprint and the IP of the real device, the presentation of that '
        'device is still checked and listed', () async {
      final sources = [for (var n = 2; n <= 11; n++) n];
      final farm = await TestFarm.start([
        TestEndpoint.silent(1),
        for (final n in sources) TestEndpoint.silent(n),
      ]);
      final peer = await TestPeer.start(carol);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(
        channel,
        identity: self,
        serverOn: first,
      );
      await s.service.syncInterfaces([first]);

      await channel.deliver(
        loopback,
        helloOf(claimOf(carol.fingerprint, farm.port)),
      );
      await until(() => farm.openAt(1) == 1);
      for (var i = 0; i < 100; i++) {
        await channel.inject(
          hostAt(sources[i % sources.length]),
          helloOf(inventedInfo(1000 + i, farm.port)),
        );
      }
      await until(
        () => channel.countFrom({for (final n in sources) '127.0.0.$n'}) >= 100,
      );
      await settle(() => farm.total);
      final busy = farm.open;
      expect(busy, greaterThan(1));

      final answer = await DeviceVerifier(identity: carol).register(
        address: loopback,
        port: s.server!.boundPort!,
        expectedFingerprint: self.fingerprint,
        self: peer.info,
      );
      expect(answer?.fingerprint, self.fingerprint);
      await until(() => s.lists(carol.fingerprint));

      final device = s.find(carol.fingerprint)!;
      expect(device.address, loopback);
      expect(device.info.port, peer.port);
      expect(farm.openAt(1), 1);
      expect(farm.open, busy);
      expect(farm.maxOpen, lessThanOrEqualTo(8));
    });

    test('one device that sends many presentations with invented '
        'fingerprints holds at most 1 check in flight and 2 queued, and '
        'another device can still present itself', () async {
      final farm = await TestFarm.start([TestEndpoint.silent(3)]);
      final peer = await TestPeer.start(carol);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first]);

      for (var i = 0; i < 20; i++) {
        s.service.handleRegistration(
          inventedInfo(2000 + i, farm.port),
          hostAt(3),
          first,
        );
      }
      await settle(() => farm.total);
      expect(farm.openAt(3), 1);

      s.service.handleRegistration(peer.info, loopback, first);
      await until(() => s.lists(carol.fingerprint));

      await farm.drain();
      expect(farm.totalAt(3), lessThanOrEqualTo(3));
      expect(farm.maxOpenAt['127.0.0.3'], 1);
    });

    group('list limit', () {
      late List<DeviceIdentity> crowd;
      late DeviceIdentity newcomer;

      setUpAll(() {
        crowd = [for (var i = 0; i < 65; i++) DeviceIdentity.generate()];
        newcomer = DeviceIdentity.generate();
      });

      test('the list stops at 64 unpaired devices, ignores new ones without '
          'trying them, still admits a paired one, and admits a new one again '
          'once another leaves', () async {
        final farm = await TestFarm.start([
          for (var i = 0; i < crowd.length; i++)
            TestEndpoint.honest(100 + i, crowd[i]),
          TestEndpoint.honest(200, newcomer),
        ]);
        final channel = await TestChannel.open([first]);
        var wave = <InternetAddress>[];
        final s = await TestSubject.create(
          channel,
          identity: self,
          scanner: (verifier) => SubnetScanner(
            verifier: verifier,
            port: farm.port,
            hostsOf: (_) => wave,
          ),
        );
        await s.paired.replaceAll([pairedDeviceOf(newcomer)]);
        await s.service.syncInterfaces([first]);

        for (var start = 0; start < crowd.length; start += 4) {
          wave = [
            for (var i = start; i < min(start + 4, crowd.length); i++)
              hostAt(100 + i),
          ];
          await s.service.rescan().timeout(const Duration(seconds: 20));
        }

        expect(farm.total, crowd.length);
        expect(s.service.current, hasLength(Limits.maxListedUnpaired));
        expect(s.unpaired, Limits.maxListedUnpaired);

        final leftOut = [
          for (var i = 0; i < crowd.length; i++)
            if (!s.lists(crowd[i].fingerprint)) 100 + i,
        ].single;
        final tried = farm.total;
        await channel.deliver(hostAt(leftOut), helloOf(farm.infoAt(leftOut)));
        await quietFor();
        expect(farm.total, tried);
        expect(s.service.current, hasLength(Limits.maxListedUnpaired));

        await channel.deliver(hostAt(200), helloOf(farm.infoAt(200)));
        await until(() => s.lists(newcomer.fingerprint));
        expect(s.find(newcomer.fingerprint)!.paired, isTrue);
        expect(s.service.current, hasLength(Limits.maxListedUnpaired + 1));
        expect(s.unpaired, Limits.maxListedUnpaired);

        final gone = s.service.current.firstWhere((d) => !d.paired);
        await channel.deliver(gone.address, byeOf(gone.info));
        await until(() => !s.lists(gone.info.fingerprint));
        await channel.deliver(hostAt(leftOut), helloOf(farm.infoAt(leftOut)));
        await until(() => s.lists(farm.infoAt(leftOut).fingerprint));

        expect(s.unpaired, Limits.maxListedUnpaired);
        expect(farm.totalAt(leftOut), 2);
      });
    });
  });

  group('leaving a trusted interface (SEC-06, RF-18)', () {
    test('syncInterfaces([]) cuts the checks in flight within 1 s, empties '
        'the queue, lets no device in afterwards, and a later hello is tried '
        'at once because a cut is not a failure', () async {
      final sources = [for (var n = 2; n <= 11; n++) n];
      final farm = await TestFarm.start([
        for (final n in sources) TestEndpoint.silent(n),
        TestEndpoint.held(12, dave),
      ]);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first]);

      await channel.deliver(hostAt(12), helloOf(farm.infoAt(12)));
      await farm.requestAt(12);
      for (var i = 0; i < 20; i++) {
        await channel.inject(
          hostAt(sources[i % sources.length]),
          helloOf(inventedInfo(1000 + i, farm.port)),
        );
      }
      await until(
        () => channel.countFrom({for (final n in sources) '127.0.0.$n'}) >= 20,
      );
      await settle(() => farm.total);
      final before = farm.total;
      expect(farm.open, greaterThan(1));
      expect(before, lessThan(21));

      await s.service.syncInterfaces([]);
      await farm.allClosed.timeout(oneSecond);
      farm.endpointAt(12).release();
      await quietFor(const Duration(milliseconds: 500));

      expect(farm.total, before);
      expect(s.service.current, isEmpty);

      await s.service.syncInterfaces([first]);
      await quietFor();
      expect(farm.total, before);

      await channel.deliver(hostAt(12), helloOf(farm.infoAt(12)));
      await until(() => s.lists(dave.fingerprint));
      expect(farm.totalAt(12), 2);
    });

    test('the devices of an interface that leaves are dropped and its '
        'hellos are ignored afterwards', () async {
      final peer = await TestPeer.start(bob);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first]);
      await channel.deliver(loopback, helloOf(peer.info));
      await until(() => s.lists(bob.fingerprint));

      await s.service.syncInterfaces([]);
      expect(s.service.current, isEmpty);
      expect(s.emitted.last, isEmpty);

      await channel.deliver(loopback, helloOf(peer.info));
      await quietFor();
      expect(s.service.current, isEmpty);
      expect(peer.registrations, hasLength(1));
    });

    test('only the checks of the interface that leaves are cut', () async {
      final farm = await TestFarm.start([
        TestEndpoint.held(12, dave),
        TestEndpoint.held(13, erin),
      ]);
      final channel = await TestChannel.open([first, second]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first, second]);

      s.service.handleRegistration(farm.infoAt(12), hostAt(12), first);
      s.service.handleRegistration(farm.infoAt(13), hostAt(13), second);
      await farm.requestAt(12);
      await farm.requestAt(13);

      await s.service.syncInterfaces([second]);
      await (await farm.linkTo(12)).closed.future.timeout(oneSecond);
      await quietFor();
      expect((await farm.linkTo(13)).isClosed, isFalse);

      farm.endpointAt(12).release();
      farm.endpointAt(13).release();
      await until(() => s.lists(erin.fingerprint));
      await quietFor();

      expect(s.find(erin.fingerprint)!.interfaceId, second.id);
      expect(s.lists(dave.fingerprint), isFalse);
    });

    test('a rescan in flight is cut within 1 s when the interface leaves, '
        'ends, and lets nothing in', () async {
      final scanned = [for (var n = 20; n < 60; n++) n];
      final farm = await TestFarm.start([
        TestEndpoint.held(12, dave),
        for (final n in scanned) TestEndpoint.silent(n),
      ]);
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(
        channel,
        identity: self,
        scanner: (verifier) => SubnetScanner(
          verifier: verifier,
          port: farm.port,
          hostsOf: (_) => [hostAt(12), for (final n in scanned) hostAt(n)],
        ),
      );
      await s.service.syncInterfaces([first]);

      final scan = s.service.rescan();
      await farm.requestAt(12);
      await until(() => farm.openIn(scanned) > 0);
      await settle(() => farm.total);
      final before = farm.total;

      await s.service.syncInterfaces([]);
      await farm.allClosed.timeout(oneSecond);
      await scan.timeout(oneSecond);
      farm.endpointAt(12).release();
      await quietFor(const Duration(milliseconds: 500));

      expect(farm.total, before);
      expect(s.service.current, isEmpty);
    });

    test('a rescan in flight is cut when one of two interfaces leaves, so '
        'nothing found through it gets in (v2.10 point 4)', () async {
      final scanned = [for (var n = 20; n < 40; n++) n];
      final farm = await TestFarm.start([
        TestEndpoint.held(12, dave),
        for (final n in scanned) TestEndpoint.silent(n),
      ]);
      final channel = await TestChannel.open([first, second]);
      final s = await TestSubject.create(
        channel,
        identity: self,
        scanner: (verifier) => SubnetScanner(
          verifier: verifier,
          port: farm.port,
          hostsOf: (iface) => iface.id == second.id
              ? [hostAt(12), for (final n in scanned) hostAt(n)]
              : const [],
        ),
      );
      await s.service.syncInterfaces([first, second]);

      final scan = s.service.rescan();
      await farm.requestAt(12);
      await settle(() => farm.total);

      await s.service.syncInterfaces([first]);
      await farm.allClosed.timeout(oneSecond);
      await scan.timeout(oneSecond);
      farm.endpointAt(12).release();
      await quietFor(const Duration(milliseconds: 500));

      expect(s.lists(dave.fingerprint), isFalse);
      expect(s.service.current, isEmpty);
    });
  });

  group('stop (RF-51)', () {
    test('stop in the middle of checks and of a rescan leaves no uncaught '
        'error, cuts every connection within 1 s, ends the rescan, closes '
        'devices and makes later events do nothing', () async {
      final errors = await uncaughtErrorsOf(() async {
        final sources = [for (var n = 2; n <= 11; n++) n];
        final scanned = [for (var n = 20; n < 60; n++) n];
        final farm = await TestFarm.start([
          TestEndpoint.held(12, dave),
          for (final n in sources) TestEndpoint.silent(n),
          for (final n in scanned) TestEndpoint.silent(n),
        ]);
        final peer = await TestPeer.start(bob);
        final channel = await TestChannel.open([first]);
        final s = await TestSubject.create(
          channel,
          identity: self,
          announceInterval: fastInterval,
          scanner: (verifier) => SubnetScanner(
            verifier: verifier,
            port: farm.port,
            hostsOf: (_) => [for (final n in scanned) hostAt(n)],
          ),
        );
        await s.service.syncInterfaces([first]);
        await channel.deliver(hostAt(12), helloOf(farm.infoAt(12)));
        await farm.requestAt(12);
        for (var i = 0; i < 20; i++) {
          await channel.inject(
            hostAt(sources[i % sources.length]),
            helloOf(inventedInfo(3000 + i, farm.port)),
          );
        }
        final scan = s.service.rescan();
        await until(() => farm.openIn(scanned) > 0);
        await settle(() => farm.total);
        final emissions = s.emitted.length;

        await s.service.stop(sayGoodbye: false);
        await farm.allClosed.timeout(oneSecond);
        await scan.timeout(oneSecond);
        farm.endpointAt(12).release();
        await quietFor(const Duration(milliseconds: 100));
        final tried = farm.total;
        final announced = channel.of(self.fingerprint).length;

        s.service.handleRegistration(peer.info, loopback, first);
        s.service.announceNow();
        await channel.deliver(
          hostAt(2),
          helloOf(inventedInfo(4000, farm.port)),
        );
        await quietFor(const Duration(milliseconds: 500));

        expect(farm.total, tried);
        expect(peer.registrations, isEmpty);
        expect(channel.of(self.fingerprint), hasLength(announced));
        expect(s.emitted, hasLength(emissions));
        expect(s.done, isTrue);
        expect(s.lists(dave.fingerprint), isFalse);
      });

      expect(errors, isEmpty);
    });

    test('stop is idempotent: called three times it sends one bye per '
        'active interface once, and afterwards neither announceNow nor '
        'syncInterfaces send anything, while the channel stays open', () async {
      final channel = await TestChannel.open([first, second]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first, second]);
      await until(() => channel.of(self.fingerprint).length == 2);
      final before = channel.received.length;

      await Future.wait([
        s.service.stop(sayGoodbye: true),
        s.service.stop(sayGoodbye: true),
      ]);
      await s.service.stop(sayGoodbye: true);
      await until(
        () =>
            channel
                .of(self.fingerprint, kind: AnnouncementKind.bye, skip: before)
                .length >=
            2,
      );
      s.service.announceNow();
      await s.service.syncInterfaces([first]);
      await quietFor();

      expect(
        channel.of(self.fingerprint, kind: AnnouncementKind.bye, skip: before),
        hasLength(2),
      );
      expect(
        channel.of(
          self.fingerprint,
          kind: AnnouncementKind.hello,
          skip: before,
        ),
        isEmpty,
      );
      expect(s.done, isTrue);
      await channel.deliver(hostAt(2), helloOf(inventedInfo(1, 40000)));
    });

    test('stop(sayGoodbye: false) sends no bye', () async {
      final channel = await TestChannel.open([first]);
      final s = await TestSubject.create(channel, identity: self);
      await s.service.syncInterfaces([first]);
      await until(() => channel.of(self.fingerprint).length == 1);

      await s.service.stop(sayGoodbye: false);
      await quietFor();

      expect(channel.of(self.fingerprint, kind: AnnouncementKind.bye), isEmpty);
      expect(s.done, isTrue);
    });
  });

  group('E840: leaving one interface cuts only its part of a rescan (RF-534, '
      'S5) [SEG]', () {
    test('with two interfaces and many slow hosts, leaving one mid-scan '
        'probes nothing more through it, cuts its probe in flight and the '
        'search goes on and finds the device of the other', () async {
      final leaving = [for (var n = 20; n < 170; n++) n];
      final staying = [for (var n = 170; n < 180; n++) n];
      final farm = await TestFarm.start([
        TestEndpoint.held(12, dave),
        for (final n in leaving) TestEndpoint.silent(n),
        for (final n in staying) TestEndpoint.silent(n),
        TestEndpoint.honest(180, bob),
      ]);
      final channel = await TestChannel.open([first, second]);
      final asked = <String>[];
      final s = await TestSubject.create(
        channel,
        identity: self,
        scanner: (verifier) => SubnetScanner(
          verifier: verifier,
          port: farm.port,
          hostsOf: (iface) {
            asked.add(iface.id);
            return iface.id == second.id
                ? [hostAt(12), for (final n in leaving) hostAt(n)]
                : [for (final n in staying) hostAt(n), hostAt(180)];
          },
        ),
      );
      await s.service.syncInterfaces([second, first]);

      final scan = s.service.rescan();
      await farm.requestAt(12);
      final probedBefore =
          farm.totalAt(12) + leaving.fold(0, (sum, n) => sum + farm.totalAt(n));
      expect(probedBefore, lessThan(leaving.length + 1));

      await s.service.syncInterfaces([first]);
      await (farm.linkTo(12).then((l) => l.closed.future)).timeout(oneSecond);
      await scan.timeout(scaled(const Duration(seconds: 10)));
      farm.endpointAt(12).release();
      await quietFor(const Duration(milliseconds: 500));

      final probedAfter =
          farm.totalAt(12) + leaving.fold(0, (sum, n) => sum + farm.totalAt(n));
      expect(probedAfter, probedBefore, reason: 'no new probe through it');
      expect(farm.openIn([12, ...leaving]), 0);
      expect(s.lists(dave.fingerprint), isFalse);
      expect(s.lists(bob.fingerprint), isTrue);
      expect(s.find(bob.fingerprint)!.interfaceId, first.id);
      expect(farm.totalAt(180), 1);
      expect(asked.toSet(), {first.id, second.id});
    });

    test('control: stopping the whole service still ends the scan at once '
        'and finds nothing', () async {
      final farm = await TestFarm.start([
        TestEndpoint.held(12, dave),
        for (var n = 20; n < 40; n++) TestEndpoint.silent(n),
        TestEndpoint.honest(80, bob),
      ]);
      final channel = await TestChannel.open([first, second]);
      final s = await TestSubject.create(
        channel,
        identity: self,
        scanner: (verifier) => SubnetScanner(
          verifier: verifier,
          port: farm.port,
          hostsOf: (iface) => iface.id == second.id
              ? [hostAt(12), for (var n = 20; n < 40; n++) hostAt(n)]
              : [hostAt(80)],
        ),
      );
      await s.service.syncInterfaces([second, first]);

      final scan = s.service.rescan();
      await farm.requestAt(12);
      await s.service.stop(sayGoodbye: false);

      await scan.timeout(oneSecond);
      await farm.allClosed.timeout(oneSecond);
      farm.endpointAt(12).release();
      expect(s.lists(dave.fingerprint), isFalse);
    });
  });
}
