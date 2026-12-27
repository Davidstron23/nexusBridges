import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:nexus_bridges_core/src/identity/identity.dart';
import 'package:nexus_bridges_core/src/pairing/pairing.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/server/server.dart';
import 'package:nexus_bridges_core/src/storage/storage.dart';
import 'package:nexus_bridges_core/src/transport/transport.dart';
import 'package:test/test.dart';

import '../support/infra.dart';
import 'api_server_harness.dart';

const String uploadPath = ApiPaths.transferUpload;
const String jsonPath = ApiPaths.transferOffer;
const String transferValue = '0123456789abcdef0123456789abcdef';
const String presentedValue = 'fedcba9876543210fedcba9876543210';
const String relaxedValue = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
const int kib = 1024;
const int mib = 1024 * 1024;
const Duration settleTime = Duration(milliseconds: 300);
const Duration shortWait = Duration(seconds: 2);
const Map<String, Object?> forbiddenBody = {'error': 'forbidden'};

const Map<String, String> uploadHeaders = {
  TransferHeaders.transfer: transferValue,
  TransferHeaders.permit: presentedValue,
};

Uint8List patternOf(int length, {int seed = 0}) {
  final out = Uint8List(length);
  for (var i = 0; i < length; i++) {
    out[i] = (i * 31 + seed) % 251;
  }
  return out;
}

Stream<List<int>> chunked(Uint8List data, {int size = 64 * kib}) async* {
  for (var i = 0; i < data.length; i += size) {
    yield Uint8List.sublistView(data, i, min(i + size, data.length));
  }
}

Stream<List<int>> slowChunks(
  int chunks,
  Duration every, {
  int size = 10,
}) async* {
  for (var i = 0; i < chunks; i++) {
    await Future<void>.delayed(every);
    yield patternOf(size, seed: i);
  }
}

String describe(StreamPostResult result) => switch (result) {
  StreamPostAnswered(:final response, :final bodyComplete) =>
    'answered ${response.status} ${bodyComplete ? 'complete' : 'partial'}',
  StreamPostFailed(:final failure) => 'failed ${failure.name}',
};

Future<void> until(bool Function() condition, {Duration? limit}) async {
  final span = limit ?? scaled(waitLimit);
  final stopwatch = Stopwatch()..start();
  while (!condition()) {
    if (stopwatch.elapsed > span) throw TimeoutException('condition');
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
}

final class UploadSink {
  final BytesBuilder bytes = BytesBuilder();
  int dones = 0;
  int errors = 0;
  final Completer<void> _ended = Completer<void>();

  Future<void> get ended => _ended.future;

  int get terminals => dones + errors;

  void attach(UploadBody body) {
    body.listen(
      onData: bytes.add,
      onDone: () {
        dones++;
        _end();
      },
      onError: (Object _) {
        errors++;
        _end();
      },
    );
  }

  void _end() {
    if (!_ended.isCompleted) _ended.complete();
  }
}

typedef UploadHandle = Future<ApiReply> Function(ApiUpload upload);

final class UploadBench {
  UploadBench._(this.identity, this.paired, this.dir);

  final DeviceIdentity identity;
  final PairedDevicesStore paired;
  final Directory dir;
  final List<String> logs = [];
  final List<ApiUpload> uploads = [];
  late final ApiServer server;
  late UploadHandle handle;

  int get port => server.boundPort!;

  static Future<UploadBench> start({
    required Iterable<DeviceIdentity> pairedWith,
    UploadHandle? handle,
    List<ApiRoute> routes = const [],
    RouteLimit? limit,
  }) async {
    final identity = DeviceIdentity.generate();
    final dir = await Directory.systemTemp.createTemp('nexus_upload_');
    addTearDown(() => dir.delete(recursive: true));
    final store = PairedDevicesStore(
      JsonFileStore(File('${dir.path}${Platform.pathSeparator}paired.json')),
      ownerFingerprint: identity.fingerprint,
    );
    await store.load();
    await store.replaceAll([for (final p in pairedWith) pairedDeviceOf(p)]);
    final bench = UploadBench._(identity, store, dir);
    bench.handle =
        handle ?? (_) async => const ApiReply(200, {'state': 'saved'});
    bench.server = ApiServer(
      identity: identity,
      paired: store,
      routes: routes,
      uploadRoutes: [
        ApiUploadRoute(path: uploadPath, handle: bench._route, limit: limit),
      ],
      selfInfo: () => selfInfoOf(identity),
      onRegistered: (_, _, _) {},
      port: 0,
      log: bench.logs.add,
    );
    addTearDown(bench.server.close);
    await bench.server.syncInterfaces([loopbackInterface()]);
    return bench;
  }

  Future<ApiReply> _route(ApiUpload upload) {
    uploads.add(upload);
    return handle(upload);
  }

  Future<StreamPostResult> post(
    SecurityContext context,
    Stream<List<int>> body,
    int length, {
    Map<String, String> headers = uploadHeaders,
    Duration idle = waitLimit,
    Duration answer = waitLimit,
    void Function(int sent)? onProgress,
    void Function()? onBodySent,
  }) => postStream(
    address: loopback,
    port: port,
    path: uploadPath,
    headers: headers,
    contentLength: length,
    body: body,
    context: context,
    acceptServer: (certificate) =>
        certificateMatches(certificate, identity.fingerprint),
    idleTimeout: idle,
    answerTimeout: answer,
    onProgress: onProgress,
    onBodySent: onBodySent,
  );

  Future<TlsClient> raw(SecurityContext context) => TlsClient.connect(
    port,
    serverFingerprint: identity.fingerprint,
    context: context,
  );

  List<String> files() => [
    for (final entity in dir.listSync(recursive: true))
      entity.path.substring(dir.path.length + 1),
  ];
}

SecurityContext contextOf(DeviceIdentity identity) =>
    identity.clientContext(presentCertificate: true);

List<int> uploadHead({
  required int contentLength,
  Map<String, String> headers = uploadHeaders,
}) => httpRequest(
  'POST',
  uploadPath,
  headers: {...headers, 'content-length': '$contentLength'},
);

late DeviceIdentity client;
late DeviceIdentity stranger;

void prepareUploadIdentities() {
  client = DeviceIdentity.generate();
  stranger = DeviceIdentity.generate();
}
