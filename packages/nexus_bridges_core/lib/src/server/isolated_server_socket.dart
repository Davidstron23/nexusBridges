import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../identity/identity.dart' show DeviceIdentity;
import '../network/network.dart' show Ipv4Subnet, originAllowed;
import '../protocol/protocol.dart' show Limits;
import 'filtered_secure_server_socket.dart';

const int _blockBytes = 262144;

const int _maxBlocksInFlight = 2;

const Duration _exitGrace = Duration(seconds: 1);

enum _Command {
  credit,
  write,
  flush,
  closeWrite,
  destroy,
  relax,
  finished,
  trust,
  stopAccepting,
  close,
}

enum _Event { opened, data, gone, done, failed, flushed, flushFailed, unbound }

typedef _CommandMessage = (_Command, int, Object?);

typedef _EventMessage = (_Event, int, Object?);

typedef _Request = ({
  SendPort events,
  DeviceIdentity identity,
  List<String> trusted,
  Ipv4Subnet subnet,
  int port,
  Duration deadline,
});

typedef _Bound = ({SendPort commands, int port});

typedef _Opened = ({
  InternetAddress remoteAddress,
  int remotePort,
  Uint8List? certificateDer,
});

final class _BindFailed {
  const _BindFailed(this.error);

  final Object error;
}

String _keyOf(InternetAddress address, int port) => '${address.address}:$port';

final class IsolatedServerSocket extends StreamView<Socket>
    implements ServerSocket {
  IsolatedServerSocket._(
    this._isolate,
    this._commands,
    this.address,
    this.port,
    this._controller,
  ) : super(_controller.stream);

  static Future<IsolatedServerSocket> bind({
    required DeviceIdentity identity,
    required List<String> trusted,
    required Ipv4Subnet subnet,
    required int port,
    required Duration deadline,
  }) async {
    final events = ReceivePort();
    final ready = Completer<_Bound>();
    IsolatedServerSocket? socket;
    events.listen((message) {
      if (message is _EventMessage) {
        socket?._onEvent(message);
      } else if (message is _Bound) {
        ready.complete(message);
      } else {
        events.close();
        socket?._onExit();
        if (!ready.isCompleted) {
          ready.completeError(
            message is _BindFailed
                ? message.error
                : StateError('The server isolate ended'),
          );
        }
      }
    });
    final Isolate isolate;
    try {
      isolate = await Isolate.spawn(
        _serve,
        (
          events: events.sendPort,
          identity: identity,
          trusted: trusted,
          subnet: subnet,
          port: port,
          deadline: deadline,
        ),
        onExit: events.sendPort,
        errorsAreFatal: false,
        debugName: 'server',
      );
    } catch (_) {
      events.close();
      rethrow;
    }
    return ready.future.then(
      (bound) => socket = IsolatedServerSocket._(
        isolate,
        bound.commands,
        subnet.address,
        bound.port,
        StreamController<Socket>(),
      ),
    );
  }

  final Isolate _isolate;

  final SendPort _commands;

  final StreamController<Socket> _controller;

  final Map<int, _RemoteSocket> _sockets = {};

  final Map<String, _RemoteSocket> _tracked = {};

  final Completer<void> _exited = Completer<void>();

  final Completer<void> _unbound = Completer<void>();

  bool _closed = false;

  @override
  final InternetAddress address;

  @override
  final int port;

  Future<void> get exited => _exited.future;

  set trusted(List<String> certificatesPem) =>
      _send(_Command.trust, 0, certificatesPem);

  void dropConnections(bool Function(X509Certificate peer) shouldDrop) {
    for (final socket in _tracked.values.toList()) {
      final peer = socket.peerCertificate;
      if (peer != null && shouldDrop(peer)) socket.destroy();
    }
  }

  bool relaxDeadline(String connectionKey) {
    final socket = _tracked[connectionKey];
    if (socket == null || socket._relaxed) return false;
    final relaxed = _tracked.values.where((other) => other._relaxed).length;
    if (relaxed >= Limits.maxRelaxedConnections) return false;
    socket._relaxed = true;
    _send(_Command.relax, socket._id);
    return true;
  }

  bool isGone(String connectionKey) =>
      _tracked[connectionKey]?._peerGone ?? true;

  void dropConnection(String connectionKey) =>
      _tracked[connectionKey]?.destroy();

  void stopAccepting() => _send(_Command.stopAccepting);

  void requestFinished(String connectionKey) {
    final socket = _tracked.remove(connectionKey);
    if (socket != null) _send(_Command.finished, socket._id);
  }

  void terminate() => _isolate.kill(priority: Isolate.immediate);

  @override
  Future<ServerSocket> close() async {
    if (!_closed) {
      _closed = true;
      _endAll();
      _send(_Command.close);
      unawaited(_controller.close());
    }
    unawaited(exited.timeout(_exitGrace, onTimeout: terminate));
    await _unbound.future.timeout(_exitGrace, onTimeout: () {});
    return this;
  }

  void _send(_Command command, [int id = 0, Object? data]) =>
      _commands.send((command, id, data));

  void _endAll() {
    for (final socket in _sockets.values.toList()) {
      socket.destroy();
    }
  }

  void _onExit() {
    _endAll();
    _exited.complete();
    if (!_unbound.isCompleted) _unbound.complete();
  }

  void _onEvent(_EventMessage message) {
    final (event, id, data) = message;
    if (event == _Event.unbound) {
      _unbound.complete();
      return;
    }
    if (event == _Event.opened) {
      if (_closed) return;
      final socket = _RemoteSocket(this, id, data! as _Opened);
      _sockets[id] = socket;
      _tracked[socket._key] = socket;
      _controller.add(socket);
      return;
    }
    _sockets[id]?._onEvent(event, data);
  }
}

final class _PeerCertificate implements X509Certificate {
  const _PeerCertificate(this.der);

  @override
  final Uint8List der;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _RemoteSocket extends Stream<Uint8List> implements SecureSocket {
  _RemoteSocket(this._server, this._id, _Opened opened)
    : remoteAddress = opened.remoteAddress,
      remotePort = opened.remotePort,
      peerCertificate = switch (opened.certificateDer) {
        final der? => _PeerCertificate(der),
        null => null,
      } {
    _sink.done.ignore();
  }

  final IsolatedServerSocket _server;

  final int _id;

  late final StreamController<Uint8List> _incoming =
      StreamController<Uint8List>(onListen: _credit, onResume: _credit);

  late final IOSink _sink = IOSink(_RemoteWriter(this));

  Completer<void>? _flushing;

  int _owed = 0;

  bool _relaxed = false;

  bool _peerGone = false;

  bool _ended = false;

  @override
  final InternetAddress remoteAddress;

  @override
  final int remotePort;

  @override
  final X509Certificate? peerCertificate;

  @override
  InternetAddress get address => _server.address;

  @override
  int get port => _server.port;

  String get _key => _keyOf(remoteAddress, remotePort);

  void _credit() {
    for (; _owed > 0; _owed--) {
      _server._send(_Command.credit, _id);
    }
  }

  void _onEvent(_Event event, Object? data) {
    switch (event) {
      case _Event.data:
        _owed++;
        _incoming.add(
          (data! as TransferableTypedData).materialize().asUint8List(),
        );
        if (!_incoming.isPaused) _credit();
      case _Event.gone:
        _peerGone = true;
      case _Event.failed:
        _incoming
          ..addError(const SocketException('The connection failed'))
          ..close();
      case _Event.done:
        _incoming.close();
      case _Event.flushed:
        _settle(null);
      case _Event.flushFailed:
        _settle(const SocketException('The write failed'));
      case _Event.opened || _Event.unbound:
        break;
    }
  }

  void _settle(SocketException? error) {
    final flushing = _flushing;
    _flushing = null;
    if (error == null) {
      flushing?.complete();
    } else {
      flushing?.completeError(error);
    }
  }

  Future<void> _write(Stream<List<int>> stream) async {
    var wrote = false;
    await for (final bytes in stream) {
      if (_ended) throw const SocketException.closed();
      _server._send(_Command.write, _id, Uint8List.fromList(bytes));
      wrote = true;
    }
    if (!wrote) return;
    if (_ended) throw const SocketException.closed();
    final flushing = _flushing = Completer<void>();
    _server._send(_Command.flush, _id);
    await flushing.future;
  }

  @override
  StreamSubscription<Uint8List> listen(
    void Function(Uint8List event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) => _incoming.stream.listen(
    onData,
    onError: onError,
    onDone: onDone,
    cancelOnError: cancelOnError,
  );

  @override
  void add(List<int> data) => _sink.add(data);

  @override
  Future<dynamic> addStream(Stream<List<int>> stream) =>
      _sink.addStream(stream);

  @override
  Future<dynamic> flush() => _sink.flush();

  @override
  Future<dynamic> close() => _sink.close();

  @override
  Future<dynamic> get done => _sink.done;

  @override
  void destroy() {
    if (_ended) return;
    _ended = true;
    _peerGone = true;
    _server._send(_Command.destroy, _id);
    _server._sockets.remove(_id);
    if (identical(_server._tracked[_key], this)) _server._tracked.remove(_key);
    _incoming.close();
    _settle(const SocketException.closed());
  }

  @override
  bool setOption(SocketOption option, bool enabled) => true;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _RemoteWriter implements StreamConsumer<List<int>> {
  const _RemoteWriter(this._socket);

  final _RemoteSocket _socket;

  @override
  Future<void> addStream(Stream<List<int>> stream) => _socket._write(stream);

  @override
  Future<void> close() async =>
      _socket._server._send(_Command.closeWrite, _socket._id);
}

final class _Link {
  _Link(this.id, this.key, this.socket, this._events) {
    _subscription = socket.listen(
      _onData,
      onError: (Object _) => _finish(_Event.failed),
      onDone: () => _finish(_Event.done),
      cancelOnError: true,
    );
  }

  final int id;

  final String key;

  final Socket socket;

  final SendPort _events;

  late final StreamSubscription<Uint8List> _subscription;

  List<Uint8List> _pending = [];

  int _pendingBytes = 0;

  int _inFlight = 0;

  _Event? _ending;

  bool _told = false;

  void _onData(Uint8List chunk) {
    _pending.add(chunk);
    _pendingBytes += chunk.length;
    _pump();
    if (_pendingBytes >= _blockBytes) _subscription.pause();
  }

  void _finish(_Event ending) {
    if (_ending != null) return;
    _ending = ending;
    _events.send((_Event.gone, id, null));
    _pump();
  }

  void credit() {
    _inFlight--;
    _pump();
  }

  void _pump() {
    if (_pending.isNotEmpty && _inFlight < _maxBlocksInFlight) {
      _inFlight++;
      _events.send((_Event.data, id, TransferableTypedData.fromList(_pending)));
      _pending = [];
      _pendingBytes = 0;
      if (_subscription.isPaused) _subscription.resume();
    }
    final ending = _ending;
    if (ending != null && _pending.isEmpty && !_told) {
      _told = true;
      _events.send((ending, id, null));
    }
  }

  Future<void> flush() async {
    var event = _Event.flushed;
    try {
      await socket.flush();
    } catch (_) {
      event = _Event.flushFailed;
    }
    _events.send((event, id, null));
  }
}

Future<void> _serve(_Request request) async {
  final events = request.events;
  final FilteredSecureServerSocket server;
  try {
    server = await FilteredSecureServerSocket.bind(
      address: request.subnet.address,
      port: request.port,
      context: request.identity.serverContext(
        trustedCertificatesPem: request.trusted,
      ),
      allowOrigin: (remote) => originAllowed(remote, request.subnet),
      deadline: request.deadline,
    );
  } catch (e) {
    Isolate.exit(events, _BindFailed(e));
  }
  final commands = ReceivePort();
  final links = <int, _Link>{};
  final current = <String, int>{};
  var nextId = 0;

  server.listen((socket) {
    final _Link link;
    try {
      final remoteAddress = socket.remoteAddress;
      final remotePort = socket.remotePort;
      final certificateDer = (socket as SecureSocket).peerCertificate?.der;
      socket.setOption(SocketOption.tcpNoDelay, true);
      final id = nextId++;
      events.send((
        _Event.opened,
        id,
        (
          remoteAddress: remoteAddress,
          remotePort: remotePort,
          certificateDer: certificateDer,
        ),
      ));
      link = _Link(id, _keyOf(remoteAddress, remotePort), socket, events);
    } catch (_) {
      socket.destroy();
      return;
    }
    links[link.id] = link;
    current[link.key] = link.id;
  });

  commands.listen((message) async {
    final (command, id, data) = message as _CommandMessage;
    switch (command) {
      case _Command.trust:
        try {
          server.context = request.identity.serverContext(
            trustedCertificatesPem: data! as List<String>,
          );
        } catch (_) {
          Isolate.exit();
        }
      case _Command.stopAccepting:
        await server.stopAccepting();
      case _Command.close:
        commands.close();
        await server.close();
        events.send((_Event.unbound, 0, null));
      default:
        final link = links[id];
        if (link == null) return;
        final tracked = current[link.key] == id;
        switch (command) {
          case _Command.credit:
            link.credit();
          case _Command.write:
            link.socket.add(data! as Uint8List);
          case _Command.flush:
            await link.flush();
          case _Command.closeWrite:
            await link.socket.close();
          case _Command.relax:
            if (tracked) server.relaxDeadline(link.key);
          case _Command.finished:
            if (tracked) server.requestFinished(link.key);
          default:
            if (tracked) {
              server.dropConnection(link.key);
              current.remove(link.key);
            }
            links.remove(id);
            link.socket.destroy();
        }
    }
  });
  events.send((commands: commands.sendPort, port: server.port));
}
