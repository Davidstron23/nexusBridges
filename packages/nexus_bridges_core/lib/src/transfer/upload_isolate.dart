import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../identity/identity.dart' show DeviceIdentity, certificateMatches;
import '../protocol/protocol.dart' show Limits;
import '../transport/transport.dart'
    show
        AbortSignal,
        StreamPostFailed,
        StreamPostFailure,
        StreamPostResult,
        postStream;

const int isolatedUploadBytes = 67108864;

const int _windowChunks = 4;
const Duration _progressGap = Duration(milliseconds: 50);

enum _Command { end, sourceError, abort }

enum _Event { credit, bodySent }

typedef _Request = ({
  SendPort port,
  DeviceIdentity identity,
  String fingerprint,
  String address,
  String? sourceAddress,
  int remotePort,
  String path,
  Map<String, String> headers,
  int contentLength,
  Duration idleTimeout,
  Duration answerTimeout,
});

Future<StreamPostResult> postStreamIsolated({
  required DeviceIdentity identity,
  required String fingerprint,
  required InternetAddress address,
  required int port,
  required InternetAddress? sourceAddress,
  required String path,
  required Map<String, String> headers,
  required int contentLength,
  required Stream<List<int>> body,
  required Duration idleTimeout,
  required Duration answerTimeout,
  required void Function(int sent) onProgress,
  required void Function() onBodySent,
  AbortSignal? abort,
}) async {
  final events = ReceivePort();
  final result = Completer<StreamPostResult>();
  StreamSubscription<List<int>>? source;
  SendPort? commands;
  Isolate? isolate;
  var sent = 0;
  var inFlight = 0;

  void finish(StreamPostResult value) {
    if (!result.isCompleted) result.complete(value);
  }

  final remove = abort?.onAbort(() {
    commands?.send(_Command.abort);
    finish(StreamPostFailed(StreamPostFailure.aborted, sent: sent));
  });

  void begin(SendPort port) {
    commands = port;
    if (result.isCompleted) {
      port.send(_Command.abort);
      return;
    }
    final subscription = source = body.listen(
      null,
      onError: (Object _) => port.send(_Command.sourceError),
      onDone: () => port.send(_Command.end),
      cancelOnError: true,
    );
    subscription.onData((chunk) {
      if (chunk.isEmpty) return;
      port.send(
        TransferableTypedData.fromList([
          chunk is Uint8List ? chunk : Uint8List.fromList(chunk),
        ]),
      );
      if (++inFlight >= _windowChunks) subscription.pause();
    });
  }

  events.listen((message) {
    if (message is SendPort) {
      begin(message);
    } else if (result.isCompleted) {
      return;
    } else if (message is int) {
      sent = message;
      _guarded(() => onProgress(message));
    } else if (message == _Event.credit) {
      inFlight--;
      if (source?.isPaused ?? false) source?.resume();
    } else if (message == _Event.bodySent) {
      _guarded(onBodySent);
    } else if (message is StreamPostResult) {
      finish(message);
    } else {
      finish(StreamPostFailed(StreamPostFailure.connectionLost, sent: sent));
    }
  });

  try {
    if (!result.isCompleted) {
      isolate = await Isolate.spawn(_uploadMain, (
        port: events.sendPort,
        identity: identity,
        fingerprint: fingerprint,
        address: address.address,
        sourceAddress: sourceAddress?.address,
        remotePort: port,
        path: path,
        headers: headers,
        contentLength: contentLength,
        idleTimeout: idleTimeout,
        answerTimeout: answerTimeout,
      ), onExit: events.sendPort);
    }
    return await result.future;
  } finally {
    remove?.call();
    events.close();
    if (commands == null) isolate?.kill(priority: Isolate.immediate);
    final subscription = source;
    if (subscription != null) {
      unawaited(subscription.cancel().catchError((Object _) {}));
    }
  }
}

void _guarded(void Function() callback) {
  try {
    callback();
  } catch (_) {
    return;
  }
}

Future<void> _uploadMain(_Request request) async {
  final port = request.port;
  final commands = ReceivePort();
  final pending = Queue<Object?>();
  final abort = AbortSignal();
  Completer<void>? wake;
  commands.listen((message) {
    if (message == _Command.abort) abort.abort();
    pending.add(message);
    wake?.complete();
    wake = null;
  });
  port.send(commands.sendPort);

  Stream<List<int>> body() async* {
    while (true) {
      while (pending.isEmpty) {
        await (wake ??= Completer<void>()).future;
      }
      final message = pending.removeFirst();
      if (message is! TransferableTypedData) {
        if (message == _Command.end) return;
        throw const FileSystemException('The upload source failed');
      }
      yield message.materialize().asUint8List();
      port.send(_Event.credit);
    }
  }

  final reported = Stopwatch()..start();
  var first = true;
  final result = await postStream(
    address: InternetAddress(request.address),
    port: request.remotePort,
    path: request.path,
    headers: request.headers,
    contentLength: request.contentLength,
    body: body(),
    context: request.identity.clientContext(presentCertificate: true),
    acceptServer: (certificate) =>
        certificateMatches(certificate, request.fingerprint),
    sourceAddress: switch (request.sourceAddress) {
      final address? => InternetAddress(address),
      null => null,
    },
    idleTimeout: request.idleTimeout,
    answerTimeout: request.answerTimeout,
    maxResponseBytes: Limits.maxTransferBodyBytes,
    onProgress: (sent) {
      if (!first &&
          sent < request.contentLength &&
          reported.elapsed < _progressGap) {
        return;
      }
      first = false;
      reported.reset();
      port.send(sent);
    },
    onBodySent: () => port.send(_Event.bodySent),
    abort: abort,
  );
  commands.close();
  Isolate.exit(port, result);
}
