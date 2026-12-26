import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:nexus_bridges_core/src/identity/identity.dart';
import 'package:nexus_bridges_core/src/transfer/upload_isolate.dart';
import 'package:nexus_bridges_core/src/transport/transport.dart';
import 'package:test/test.dart';

const _mib = 1048576;
const _wait = Duration(seconds: 20);

final class _Peer {
  _Peer(this.server);

  final SecureServerSocket server;
  final received = BytesBuilder(copy: false);
  final sockets = <SecureSocket>[];
  final arrived = Completer<void>();
  final closed = Completer<void>();
  bool paused = false;
  void Function()? resume;
  int answerAfter = -1;

  int get bodyLength {
    final head = _headEnd;
    return head < 0 ? 0 : received.length - head - 4;
  }

  int _headEnd = -1;

  static Future<_Peer> start(DeviceIdentity identity) async {
    final server = await SecureServerSocket.bind(
      InternetAddress.loopbackIPv4,
      0,
      identity.serverContext(trustedCertificatesPem: const []),
    );
    final peer = _Peer(server);
    server.listen(peer._accept, onError: (Object _) {});
    addTearDown(() async {
      for (final socket in peer.sockets) {
        socket.destroy();
      }
      await server.close();
    });
    return peer;
  }

  void _accept(SecureSocket socket) {
    sockets.add(socket);
    socket.done.ignore();
    late final StreamSubscription<Uint8List> subscription;
    subscription = socket.listen(
      (chunk) {
        received.add(chunk);
        if (_headEnd < 0) {
          _headEnd = latin1.decode(received.toBytes()).indexOf('\r\n\r\n');
        }
        if (!arrived.isCompleted) arrived.complete();
        if (paused && resume == null) {
          subscription.pause();
          resume = subscription.resume;
        }
        if (bodyLength == answerAfter) {
          socket
            ..write('HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n{}')
            ..close().ignore();
        }
      },
      onError: (Object _) => _finish(),
      onDone: _finish,
      cancelOnError: true,
    );
  }

  void _finish() {
    if (!closed.isCompleted) closed.complete();
  }
}

Uint8List _pattern(int length) {
  final bytes = Uint8List(length);
  for (var i = 0; i < length; i++) {
    bytes[i] = (i * 31 + (i >> 9)) & 0xff;
  }
  return bytes;
}

void main() {
  late DeviceIdentity alice;
  late DeviceIdentity bob;

  setUpAll(() {
    alice = DeviceIdentity.generate();
    bob = DeviceIdentity.generate();
  });

  Future<StreamPostResult> send(
    _Peer peer, {
    required Stream<List<int>> body,
    required int length,
    String? fingerprint,
    Duration idle = _wait,
    void Function(int sent)? onProgress,
    void Function()? onBodySent,
    AbortSignal? abort,
  }) => postStreamIsolated(
    identity: bob,
    fingerprint: fingerprint ?? alice.fingerprint,
    address: InternetAddress.loopbackIPv4,
    port: peer.server.port,
    sourceAddress: null,
    path: '/api/x',
    headers: const {'x-a': 'b'},
    contentLength: length,
    body: body,
    idleTimeout: idle,
    answerTimeout: _wait,
    onProgress: onProgress ?? (_) {},
    onBodySent: onBodySent ?? () {},
    abort: abort,
  );

  StreamPostFailure? failureOf(StreamPostResult result) =>
      result is StreamPostFailed ? result.failure : null;

  test('the body arrives byte for byte, progress grows to the total and '
      'onBodySent fires once at the end', () async {
    final peer = await _Peer.start(alice);
    final data = _pattern(5 * _mib + 123);
    peer.answerAfter = data.length;
    final events = <int>[];

    final result = await send(
      peer,
      body: Stream.fromIterable([
        for (var at = 0; at < data.length; at += 70001)
          Uint8List.sublistView(data, at, (at + 70001).clamp(0, data.length)),
      ]),
      length: data.length,
      onProgress: events.add,
      onBodySent: () => events.add(-1),
    );

    expect(result, isA<StreamPostAnswered>());
    expect((result as StreamPostAnswered).bodyComplete, isTrue);
    expect(result.response.status, 200);
    final all = peer.received.toBytes();
    expect(
      Uint8List.sublistView(all, all.length - data.length),
      orderedEquals(data),
    );
    expect(events.last, -1);
    expect(events.where((e) => e == -1), hasLength(1));
    final progress = events.sublist(0, events.length - 1);
    expect(progress.last, data.length);
    for (var i = 1; i < progress.length; i++) {
      expect(progress[i], greaterThan(progress[i - 1]));
    }
  });

  test('a peer with another fingerprint receives nothing and the source is '
      'not consumed whole', () async {
    final peer = await _Peer.start(alice);
    var produced = 0;

    final result = await send(
      peer,
      fingerprint: bob.fingerprint,
      body: Stream.fromIterable(
        Iterable.generate(64, (_) {
          produced++;
          return Uint8List(_mib);
        }),
      ),
      length: 64 * _mib,
    );

    expect(failureOf(result), StreamPostFailure.notConnected);
    expect(peer.received.length, 0);
    expect(produced, lessThan(10));
  });

  test('a source error ends in sourceError after sending what came '
      'before', () async {
    final peer = await _Peer.start(alice);
    final body = StreamController<List<int>>()
      ..add(Uint8List(300000))
      ..addError(const FileSystemException('gone'));

    final result = await send(peer, body: body.stream, length: 9 * _mib);

    expect(failureOf(result), StreamPostFailure.sourceError);
    expect((result as StreamPostFailed).sent, 300000);
  });

  test('aborting ends at once, cancels the source and closes the '
      'connection', () async {
    final peer = await _Peer.start(alice);
    peer.paused = true;
    final abort = AbortSignal();
    final cancelled = Completer<void>();
    final body = StreamController<List<int>>(onCancel: cancelled.complete)
      ..add(Uint8List(_mib));

    final sending = send(
      peer,
      body: body.stream,
      length: 9 * _mib,
      abort: abort,
    );
    await peer.arrived.future.timeout(_wait);
    abort.abort();

    expect(failureOf(await sending), StreamPostFailure.aborted);
    await cancelled.future.timeout(_wait);
    peer.resume!();
    await peer.closed.future.timeout(const Duration(seconds: 5));
    expect(abort.listenerCount, 0);
  });

  test('callbacks that throw do not break the upload', () async {
    final peer = await _Peer.start(alice);
    peer.answerAfter = _mib;

    final result = await send(
      peer,
      body: Stream.value(Uint8List(_mib)),
      length: _mib,
      onProgress: (_) => throw StateError('progress'),
      onBodySent: () => throw StateError('sent'),
    );

    expect(result, isA<StreamPostAnswered>());
  });

  test('aborting before it starts does not connect', () async {
    final peer = await _Peer.start(alice);
    final abort = AbortSignal()..abort();

    final result = await send(
      peer,
      body: Stream.value(Uint8List(_mib)),
      length: _mib,
      abort: abort,
    );

    expect(failureOf(result), StreamPostFailure.aborted);
    expect(peer.sockets, isEmpty);
  });

  test('aborting while the isolate starts sends nothing and leaves no '
      'connection', () async {
    final peer = await _Peer.start(alice);
    final abort = AbortSignal();

    final sending = send(
      peer,
      body: Stream.value(Uint8List(_mib)),
      length: 9 * _mib,
      abort: abort,
    );
    abort.abort();

    expect(failureOf(await sending), StreamPostFailure.aborted);
    await Future<void>.delayed(const Duration(seconds: 1));
    if (peer.sockets.isNotEmpty) await peer.closed.future.timeout(_wait);
    expect(peer.received.length, 0);
  });

  test('a peer that stops reading holds the source back and ends in '
      'stalled', () async {
    final peer = await _Peer.start(alice);
    peer.paused = true;
    var produced = 0;

    final result = await send(
      peer,
      body: Stream.fromIterable(
        Iterable.generate(256, (_) {
          produced++;
          return Uint8List(_mib);
        }),
      ),
      length: 256 * _mib,
      idle: const Duration(seconds: 1),
    );

    expect(failureOf(result), StreamPostFailure.stalled);
    expect(produced, lessThan(40));
  });
}
