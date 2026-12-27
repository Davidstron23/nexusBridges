import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:nexus_bridges_core/src/discovery/discovery.dart';
import 'package:nexus_bridges_core/src/identity/identity.dart';
import 'package:nexus_bridges_core/src/network/network.dart';
import 'package:nexus_bridges_core/src/pairing/pairing.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/server/server.dart';
import 'package:nexus_bridges_core/src/storage/storage.dart';
import 'package:test/test.dart';

import '../support/infra.dart';
import '../server/api_server_harness.dart'
    show jsonContentType, loopback, presenting;

typedef ChannelEvent = (Announcement, InternetAddress, ActiveInterface);

const Duration eventLimit = Duration(seconds: 5);
const Duration oneSecond = Duration(seconds: 1);
const Duration silence = Duration(milliseconds: 300);
const Duration neverInterval = Duration(hours: 1);
const Duration fastInterval = Duration(milliseconds: 50);
const Duration failureCooldown = Duration(seconds: 9);

late String loopbackName;

InternetAddress hostAt(int last) => InternetAddress('127.0.0.$last');

ActiveInterface ifaceAt(String address, {int prefixLength = 8}) =>
    ActiveInterface(
      id: 'loopback#$address/$prefixLength',
      adapterId: 'loopback',
      friendlyName: loopbackName,
      subnet: Ipv4Subnet(InternetAddress(address), prefixLength),
    );

String fingerprintOf(int seed) =>
    seed.toRadixString(16).toUpperCase().padLeft(64, 'E');

DeviceInfo claimOf(String fingerprint, int port, {String name = 'Claimed'}) =>
    DeviceInfo(
      name: name,
      fingerprint: fingerprint,
      port: port,
      protocol: protocolVersion,
      deviceType: DeviceType.desktop,
    );

DeviceInfo inventedInfo(int seed, int port) =>
    claimOf(fingerprintOf(seed), port, name: 'Invented $seed');

Announcement helloOf(DeviceInfo info) =>
    Announcement(AnnouncementKind.hello, info);

Announcement byeOf(DeviceInfo info) => Announcement(AnnouncementKind.bye, info);

final RegExp _contentLength = RegExp(
  r'content-length:\s*(\d+)',
  caseSensitive: false,
);

bool _isCompleteRequest(List<int> bytes) {
  final text = latin1.decode(bytes);
  final end = text.indexOf('\r\n\r\n');
  if (end < 0) return false;
  final match = _contentLength.firstMatch(text.substring(0, end));
  final length = match == null ? 0 : int.parse(match.group(1)!);
  return bytes.length >= end + 4 + length;
}

List<int> _replyOf(DeviceInfo info) {
  final body = utf8.encode(jsonEncode(info.toJson()));
  return [
    ...utf8.encode(
      'HTTP/1.1 200 OK\r\n'
      'content-type: $jsonContentType\r\n'
      'content-length: ${body.length}\r\n'
      'connection: close\r\n\r\n',
    ),
    ...body,
  ];
}

Future<void> until(bool Function() condition, {Duration? limit}) async {
  final span = limit ?? scaled(eventLimit);
  final deadline = DateTime.now().add(span);
  while (!condition()) {
    if (DateTime.now().isAfter(deadline)) {
      fail('condition not met within $span');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

Future<void> settle(
  int Function() value, {
  Duration quiet = const Duration(milliseconds: 200),
}) async {
  final deadline = DateTime.now().add(scaled(eventLimit));
  var last = value();
  var since = DateTime.now();
  while (DateTime.now().difference(since) < quiet) {
    if (DateTime.now().isAfter(deadline)) fail('value did not settle');
    await Future<void>.delayed(const Duration(milliseconds: 10));
    final current = value();
    if (current != last) {
      last = current;
      since = DateTime.now();
    }
  }
}

Future<void> quietFor([Duration wait = silence]) => Future<void>.delayed(wait);

Future<int> freeTcpPort() => pickPort(tcp: [loopback]);

Future<int> freeChannelPort() =>
    pickPort(tcp: [InternetAddress.anyIPv4], udp: [InternetAddress.anyIPv4]);

Future<PairedDevicesStore> emptyPairedStore() async {
  final dir = await Directory.systemTemp.createTemp('nexus_discovery_');
  addTearDown(() => dir.delete(recursive: true));
  final store = PairedDevicesStore(
    JsonFileStore(File('${dir.path}${Platform.pathSeparator}paired.json')),
    ownerFingerprint: 'A' * 64,
  );
  await store.load();
  return store;
}

Future<List<Object>> uncaughtErrorsOf(Future<void> Function() body) async {
  final errors = <Object>[];
  final outcome = Completer<(Object, StackTrace)?>();
  runZonedGuarded(
    () => body().then(
      (_) => outcome.complete(null),
      onError: (Object e, StackTrace s) => outcome.complete((e, s)),
    ),
    (error, _) => errors.add(error),
  );
  final failure = await outcome.future;
  if (failure != null) Error.throwWithStackTrace(failure.$1, failure.$2);
  return errors;
}

final class TestClock {
  DateTime value = DateTime.utc(2026, 10, 22, 12);

  DateTime now() => value;

  void advance(Duration by) => value = value.add(by);
}

final class TestChannel {
  TestChannel._(this.channel, this.port);

  final MulticastChannel channel;
  final int port;
  final List<ChannelEvent> received = [];
  final Map<String, RawDatagramSocket> _senders = {};

  static Future<TestChannel> open(List<ActiveInterface> active) async {
    final port = await freeChannelPort();
    final channel = MulticastChannel(port: port);
    addTearDown(channel.close);
    final fixture = TestChannel._(channel, port);
    final subscription = channel.incoming.listen(fixture.received.add);
    addTearDown(subscription.cancel);
    await channel.open();
    await channel.syncInterfaces(active);
    return fixture;
  }

  List<ChannelEvent> of(
    String fingerprint, {
    AnnouncementKind? kind,
    int skip = 0,
  }) => [
    for (final event in received.skip(skip))
      if (event.$1.info.fingerprint == fingerprint &&
          (kind == null || event.$1.kind == kind))
        event,
  ];

  int countFrom(Set<String> sources) =>
      received.where((e) => sources.contains(e.$2.address)).length;

  Future<void> inject(InternetAddress source, Announcement announcement) async {
    var socket = _senders[source.address];
    if (socket == null) {
      socket = await RawDatagramSocket.bind(source, 0, reuseAddress: false);
      addTearDown(socket.close);
      _senders[source.address] = socket;
    }
    final bytes = announcement.encode();
    final deadline = DateTime.now().add(scaled(eventLimit));
    while (socket.send(bytes, InternetAddress.loopbackIPv4, port) !=
        bytes.length) {
      if (DateTime.now().isAfter(deadline)) fail('datagram not sent');
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  Future<void> deliver(
    InternetAddress source,
    Announcement announcement,
  ) async {
    final before = received.length;
    await inject(source, announcement);
    await until(
      () => received
          .skip(before)
          .any(
            (e) =>
                e.$2.address == source.address &&
                e.$1.kind == announcement.kind &&
                e.$1.info.fingerprint == announcement.info.fingerprint,
          ),
    );
  }
}

final class TestPeer {
  TestPeer._(this.identity, this.name);

  final DeviceIdentity identity;
  final String name;
  late final ApiServer server;
  final List<(DeviceInfo, InternetAddress)> registrations = [];

  int get port => server.boundPort!;

  DeviceInfo get info => DeviceInfo(
    name: name,
    fingerprint: identity.fingerprint,
    port: port,
    protocol: protocolVersion,
    deviceType: DeviceType.desktop,
  );

  static Future<TestPeer> start(
    DeviceIdentity identity, {
    String address = '127.0.0.1',
    String name = 'Peer',
    int port = 0,
  }) async {
    final paired = await emptyPairedStore();
    final peer = TestPeer._(identity, name);
    peer.server = ApiServer(
      identity: identity,
      paired: paired,
      selfInfo: () => peer.info,
      onRegistered: (caller, from, _) => peer.registrations.add((caller, from)),
      port: port,
    );
    addTearDown(peer.server.close);
    await peer.server.syncInterfaces([ifaceAt(address)]);
    expect(peer.server.boundPort, isNotNull);
    return peer;
  }
}

final class TestSubject {
  TestSubject._(this.identity, this.paired, this.clock);

  final DeviceIdentity identity;
  final PairedDevicesStore paired;
  final TestClock clock;
  final List<String> logs = [];
  final List<List<DiscoveredDevice>> emitted = [];
  late final DiscoveryService service;
  ApiServer? server;
  int registered = 0;
  bool done = false;

  static Future<TestSubject> create(
    TestChannel channel, {
    required DeviceIdentity identity,
    TestClock? clock,
    Duration announceInterval = neverInterval,
    Duration expireInterval = oneSecond,
    Duration Function() monotonic = monotonicClock,
    SubnetScanner Function(DeviceVerifier verifier)? scanner,
    ActiveInterface? serverOn,
  }) async {
    final subject = TestSubject._(
      identity,
      await emptyPairedStore(),
      clock ?? TestClock(),
    );
    final verifier = DeviceVerifier(identity: identity);
    if (serverOn != null) {
      final server = ApiServer(
        identity: identity,
        paired: subject.paired,
        selfInfo: subject.selfInfo,
        onRegistered: (caller, from, via) {
          subject.registered++;
          subject.service.handleRegistration(caller, from, via);
        },
        port: 0,
      );
      addTearDown(server.close);
      await server.syncInterfaces([serverOn]);
      subject.server = server;
    }
    subject.service = DiscoveryService(
      identity: identity,
      selfInfo: subject.selfInfo,
      paired: subject.paired,
      channel: channel.channel,
      verifier: verifier,
      scanner:
          scanner?.call(verifier) ??
          SubnetScanner(verifier: verifier, hostsOf: (_) => const []),
      now: subject.clock.now,
      monotonic: monotonic,
      announceInterval: announceInterval,
      expireInterval: expireInterval,
      log: subject.logs.add,
    );
    addTearDown(() => subject.service.stop(sayGoodbye: false));
    final subscription = subject.service.devices.listen(
      subject.emitted.add,
      onDone: () => subject.done = true,
    );
    addTearDown(subscription.cancel);
    await subject.service.start();
    return subject;
  }

  DeviceInfo selfInfo() => DeviceInfo(
    name: 'Subject',
    fingerprint: identity.fingerprint,
    port: server?.boundPort ?? 40000,
    protocol: protocolVersion,
    deviceType: DeviceType.desktop,
  );

  DiscoveredDevice? find(String fingerprint) {
    for (final device in service.current) {
      if (device.info.fingerprint == fingerprint) return device;
    }
    return null;
  }

  bool lists(String fingerprint) => find(fingerprint) != null;

  int get unpaired => service.current.where((d) => !d.paired).length;
}

enum EndpointMode { silent, honest, held }

final class TestEndpoint {
  TestEndpoint.silent(int last)
    : address = hostAt(last),
      mode = EndpointMode.silent,
      identity = null;

  TestEndpoint.honest(int last, DeviceIdentity this.identity)
    : address = hostAt(last),
      mode = EndpointMode.honest;

  TestEndpoint.held(int last, DeviceIdentity this.identity)
    : address = hostAt(last),
      mode = EndpointMode.held;

  final InternetAddress address;
  final EndpointMode mode;
  final DeviceIdentity? identity;
  final Completer<void> _released = Completer();

  void release() {
    if (!_released.isCompleted) _released.complete();
  }
}

final class FarmLink {
  FarmLink(this.socket, this.address);

  final Socket socket;
  final String address;
  final List<int> received = [];
  final Completer<void> requested = Completer();
  final Completer<void> closed = Completer();

  bool get isClosed => closed.isCompleted;

  void finish() {
    if (!closed.isCompleted) closed.complete();
  }
}

final class TestFarm {
  TestFarm._(this.port, this.endpoints);

  final int port;
  final List<TestEndpoint> endpoints;
  final List<Future<void> Function()> _closers = [];
  final List<FarmLink> links = [];
  final Map<String, int> maxOpenAt = {};
  int maxOpen = 0;

  int get open => links.where((l) => !l.isClosed).length;

  int get total => links.length;

  int openAt(int last) =>
      links.where((l) => !l.isClosed && l.address == '127.0.0.$last').length;

  int totalAt(int last) =>
      links.where((l) => l.address == '127.0.0.$last').length;

  int openIn(Iterable<int> lasts) =>
      lasts.fold(0, (sum, last) => sum + openAt(last));

  Future<void> get allClosed =>
      Future.wait([for (final link in links) link.closed.future]);

  TestEndpoint endpointAt(int last) =>
      endpoints.firstWhere((e) => e.address.address == '127.0.0.$last');

  DeviceInfo infoAt(int last) => DeviceInfo(
    name: 'Endpoint $last',
    fingerprint: endpointAt(last).identity!.fingerprint,
    port: port,
    protocol: protocolVersion,
    deviceType: DeviceType.desktop,
  );

  Future<FarmLink> linkTo(int last) async {
    bool matches(FarmLink l) => l.address == '127.0.0.$last';
    await until(() => links.any(matches));
    return links.firstWhere(matches);
  }

  Future<void> requestAt(int last) async {
    final link = await linkTo(last);
    await link.requested.future.timeout(scaled(eventLimit));
  }

  static Future<TestFarm> start(List<TestEndpoint> endpoints) async {
    for (var attempt = 0; attempt < 10; attempt++) {
      final farm = TestFarm._(await freeTcpPort(), endpoints);
      if (await farm._bindAll()) {
        addTearDown(farm.close);
        return farm;
      }
      await farm.close();
    }
    throw StateError('no common free port for the farm');
  }

  Future<bool> _bindAll() async {
    try {
      for (final endpoint in endpoints) {
        if (endpoint.mode == EndpointMode.silent) {
          final server = await ServerSocket.bind(endpoint.address, port);
          _closers.add(server.close);
          server.listen((s) => _accept(s, endpoint), onError: (Object _) {});
        } else {
          final server = await SecureServerSocket.bind(
            endpoint.address,
            port,
            presenting(endpoint.identity!),
          );
          _closers.add(server.close);
          server.listen((s) => _accept(s, endpoint), onError: (Object _) {});
        }
      }
      return true;
    } on SocketException {
      return false;
    }
  }

  void _accept(Socket socket, TestEndpoint endpoint) {
    final link = FarmLink(socket, endpoint.address.address);
    links.add(link);
    maxOpen = max(maxOpen, open);
    final openHere = links
        .where((l) => !l.isClosed && l.address == link.address)
        .length;
    maxOpenAt[link.address] = max(maxOpenAt[link.address] ?? 0, openHere);
    socket.done.ignore();
    socket.listen(
      (chunk) {
        link.received.addAll(chunk);
        if (link.requested.isCompleted || !_isCompleteRequest(link.received)) {
          return;
        }
        link.requested.complete();
        if (endpoint.mode == EndpointMode.silent) return;
        final reply = _replyOf(infoAt(int.parse(link.address.split('.').last)));
        if (endpoint.mode == EndpointMode.honest) {
          _write(link, reply);
        } else {
          endpoint._released.future.then((_) => _write(link, reply));
        }
      },
      onError: (Object _) => link.finish(),
      onDone: link.finish,
      cancelOnError: true,
    );
  }

  static void _write(FarmLink link, List<int> reply) {
    if (link.isClosed) return;
    try {
      link.socket.add(reply);
      link.socket.close().ignore();
    } on Object {
      return;
    }
  }

  void dropAll() {
    for (final link in links) {
      if (link.isClosed) continue;
      link.socket.destroy();
      link.finish();
    }
  }

  Future<void> drain() async {
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    var last = -1;
    var since = DateTime.now();
    while (true) {
      dropAll();
      if (total != last) {
        last = total;
        since = DateTime.now();
      } else if (DateTime.now().difference(since) >= silence) {
        return;
      }
      if (DateTime.now().isAfter(deadline)) fail('the farm never went quiet');
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  Future<void> close() async {
    for (final link in links) {
      link.socket.destroy();
      link.finish();
    }
    await Future.wait([for (final close in _closers) close()]);
  }
}

final class Neighbour {
  Neighbour._(this.socket, this.channel);

  final RawDatagramSocket socket;
  final TestChannel channel;
  final List<(Announcement, InternetAddress)> heard = [];

  static Future<Neighbour> bind(
    TestChannel channel,
    InternetAddress address,
  ) async {
    final socket = await RawDatagramSocket.bind(
      address,
      channel.port,
      reuseAddress: false,
    );
    addTearDown(socket.close);
    final neighbour = Neighbour._(socket, channel);
    socket.listen((event) {
      if (event != RawSocketEvent.read) return;
      Datagram? datagram;
      while ((datagram = socket.receive()) != null) {
        final announcement = Announcement.tryDecode(datagram!.data);
        if (announcement != null) {
          neighbour.heard.add((announcement, datagram.address));
        }
      }
    });
    return neighbour;
  }

  List<Announcement> answersFrom(String fingerprint) => [
    for (final (announcement, _) in heard)
      if (announcement.info.fingerprint == fingerprint) announcement,
  ];

  Future<void> say(Announcement announcement) async {
    final before = channel.received.length;
    final bytes = announcement.encode();
    final deadline = DateTime.now().add(scaled(eventLimit));
    while (socket.send(bytes, InternetAddress.loopbackIPv4, channel.port) !=
        bytes.length) {
      if (DateTime.now().isAfter(deadline)) fail('datagram not sent');
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
    await until(
      () => channel.received
          .skip(before)
          .any(
            (e) =>
                e.$2.address == socket.address.address &&
                e.$1.kind == announcement.kind &&
                e.$1.info.fingerprint == announcement.info.fingerprint,
          ),
    );
  }
}

final class Knocks {
  Knocks._(this.port);

  final int port;
  final Map<String, int> hits = {};
  final List<ServerSocket> _servers = [];

  static Future<Knocks> start(List<InternetAddress> addresses) async {
    for (var attempt = 0; attempt < 10; attempt++) {
      final knocks = Knocks._(await freeTcpPort());
      if (await knocks._bindAll(addresses)) {
        addTearDown(knocks.close);
        return knocks;
      }
      await knocks.close();
    }
    throw StateError('no common free port for the knocks');
  }

  Future<bool> _bindAll(List<InternetAddress> addresses) async {
    try {
      for (final address in addresses) {
        final server = await ServerSocket.bind(address, port);
        _servers.add(server);
        server.listen(_accept, onError: (Object _) {});
      }
      return true;
    } on SocketException {
      return false;
    }
  }

  void _accept(Socket socket) {
    final key = socket.address.address;
    hits[key] = (hits[key] ?? 0) + 1;
    socket.destroy();
  }

  Future<void> close() async {
    await Future.wait([for (final server in _servers) server.close()]);
  }
}

final class RenamablePeer {
  RenamablePeer._(this.identity, this.name);

  final DeviceIdentity identity;
  String name;
  late final ApiServer server;
  final List<(DeviceInfo, InternetAddress)> registrations = [];

  int get port => server.boundPort!;

  DeviceInfo get info => DeviceInfo(
    name: name,
    fingerprint: identity.fingerprint,
    port: port,
    protocol: protocolVersion,
    deviceType: DeviceType.desktop,
  );

  static Future<RenamablePeer> start(
    DeviceIdentity identity, {
    required String address,
    required String name,
  }) async {
    final paired = await emptyPairedStore();
    final peer = RenamablePeer._(identity, name);
    peer.server = ApiServer(
      identity: identity,
      paired: paired,
      selfInfo: () => peer.info,
      onRegistered: (caller, from, _) => peer.registrations.add((caller, from)),
      port: 0,
    );
    addTearDown(peer.server.close);
    await peer.server.syncInterfaces([ifaceAt(address)]);
    expect(peer.server.boundPort, isNotNull);
    return peer;
  }
}

late DeviceIdentity self;
late DeviceIdentity alice;
late DeviceIdentity bob;
late DeviceIdentity carol;
late DeviceIdentity dave;
late DeviceIdentity erin;
late ActiveInterface first;
late ActiveInterface second;

Future<void> prepareDiscovery() async {
  final all = await NetworkInterface.list(includeLoopback: true);
  loopbackName = all
      .firstWhere((i) => i.addresses.any((a) => a.address == '127.0.0.1'))
      .name;
  self = DeviceIdentity.generate();
  alice = DeviceIdentity.generate();
  bob = DeviceIdentity.generate();
  carol = DeviceIdentity.generate();
  dave = DeviceIdentity.generate();
  erin = DeviceIdentity.generate();
  first = ifaceAt('127.0.0.1');
  second = ifaceAt('127.0.0.2');
}
