import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:nexus_bridges_core/src/identity/identity.dart';
import 'package:nexus_bridges_core/src/pairing/pairing.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/server/server.dart';
import 'package:nexus_bridges_core/src/storage/storage.dart';
import 'package:nexus_bridges_core/src/transport/transport.dart';
import 'package:test/test.dart';

import 'api_server_harness.dart';
import 'api_server_upload_harness.dart';

void main() {
  setUpAll(prepareUploadIdentities);

  group('E45 (RF-139, RF-165): postStream against a real upload route', () {
    test(
      '3 MiB arrive byte for byte, onProgress grows to 3 MiB, onBodySent '
      'fires once and the answer is Answered(200, bodyComplete: true)',
      () async {
        final sink = UploadSink();
        final relaxed = <bool>[];
        final bench = await UploadBench.start(
          pairedWith: [client],
          handle: (upload) async {
            relaxed.add(upload.keepAlive());
            sink.attach(upload.body);
            await sink.ended;
            return const ApiReply(200, {'state': 'saved', 'marked': true});
          },
        );
        final data = patternOf(3 * mib);
        final progress = <int>[];
        var bodySent = 0;

        final result = await bench.post(
          contextOf(client),
          chunked(data),
          data.length,
          onProgress: progress.add,
          onBodySent: () => bodySent++,
        );

        expect(describe(result), 'answered 200 complete');
        final response = (result as StreamPostAnswered).response;
        expect(jsonDecode(utf8.decode(response.body)), {
          'state': 'saved',
          'marked': true,
        });
        final received = sink.bytes.toBytes();
        expect(received.length, data.length);
        expect(received, orderedEquals(data));
        expect(sink.dones, 1);
        expect(sink.errors, 0);
        expect(relaxed, [true]);
        expect(progress, isNotEmpty);
        for (var i = 1; i < progress.length; i++) {
          expect(progress[i], greaterThan(progress[i - 1]));
        }
        expect(progress.last, data.length);
        expect(bodySent, 1);
      },
    );

    test('the handler sees the path, the client fingerprint, the origin, the '
        'interface, the announced length and the transfer headers', () async {
      final sink = UploadSink();
      final bench = await UploadBench.start(
        pairedWith: [client],
        handle: (upload) async {
          sink.attach(upload.body);
          await sink.ended;
          return const ApiReply(200, {});
        },
      );

      final result = await bench.post(
        contextOf(client),
        chunked(patternOf(1000)),
        1000,
      );

      expect(describe(result), 'answered 200 complete');
      final upload = bench.uploads.single;
      expect(upload.path, uploadPath);
      expect(upload.clientFingerprint, client.fingerprint);
      expect(upload.remoteAddress, loopback);
      expect(upload.via.id, loopbackInterface().id);
      expect(upload.contentLength, 1000);
      expect(upload.headers, uploadHeaders);
    });

    test('an empty body (0 bytes) reaches the handler with contentLength 0 '
        'and a single onDone', () async {
      final sink = UploadSink();
      final bench = await UploadBench.start(
        pairedWith: [client],
        handle: (upload) async {
          sink.attach(upload.body);
          await sink.ended;
          return const ApiReply(200, {});
        },
      );
      var bodySent = 0;

      final result = await bench.post(
        contextOf(client),
        const Stream<List<int>>.empty(),
        0,
        onBodySent: () => bodySent++,
      );

      expect(describe(result), 'answered 200 complete');
      expect(bench.uploads.single.contentLength, 0);
      expect(sink.bytes.length, 0);
      expect(sink.dones, 1);
      expect(sink.errors, 0);
      expect(bodySent, 1);
    });

    test('afterResponse of an upload reply runs once, after the answer has '
        'reached the client', () async {
      final sink = UploadSink();
      var after = 0;
      final bench = await UploadBench.start(
        pairedWith: [client],
        handle: (upload) async {
          sink.attach(upload.body);
          await sink.ended;
          return ApiReply(200, const {}, afterResponse: () => after++);
        },
      );

      final result = await bench.post(
        contextOf(client),
        chunked(patternOf(10)),
        10,
      );

      expect(describe(result), 'answered 200 complete');
      await until(() => after > 0);
      await Future<void>.delayed(settleTime);
      expect(after, 1);
    });
  });

  group('upload headers (plan, server: "headers")', () {
    test('only x-nexusbridges-* headers with a single value reach the '
        'handler, with lower case names', () async {
      final sink = UploadSink();
      final bench = await UploadBench.start(
        pairedWith: [client],
        handle: (upload) async {
          sink.attach(upload.body);
          await sink.ended;
          return const ApiReply(200, {});
        },
      );
      final raw = await bench.raw(contextOf(client));
      final head = StringBuffer(
        'POST $uploadPath HTTP/1.1\r\n'
        'host: 127.0.0.1\r\n'
        'content-length: 4\r\n'
        'X-NexusBridges-Transfer: $transferValue\r\n'
        'x-nexusbridges-permit: one\r\n'
        'x-nexusbridges-permit: two\r\n'
        'X-NEXUSBRIDGES-EXTRA: e\r\n'
        'x-other: z\r\n'
        'authorization: none\r\n'
        '\r\n',
      );

      raw.write([...utf8.encode(head.toString()), 1, 2, 3, 4]);
      final reply = await raw.reply();

      expect(reply?.status, 200);
      expect(bench.uploads.single.headers, {
        TransferHeaders.transfer: transferValue,
        'x-nexusbridges-extra': 'e',
      });
      expect(sink.bytes.toBytes(), [1, 2, 3, 4]);
    });

    test('without Content-Length the handler sees contentLength -1', () async {
      final bench = await UploadBench.start(
        pairedWith: [client],
        handle: (_) async => const ApiReply(403, forbiddenBody),
      );
      final raw = await bench.raw(contextOf(client));

      raw.write(httpRequest('POST', uploadPath, headers: uploadHeaders));
      final reply = await raw.reply();

      expect(reply?.status, 403);
      expect(bench.uploads.single.contentLength, -1);
    });
  });

  group('E42: the upload body waits paused until the route listens', () {
    test('a route that waits 200 ms before listening receives every byte, in '
        'order', () async {
      final sink = UploadSink();
      final bench = await UploadBench.start(
        pairedWith: [client],
        handle: (upload) async {
          await Future<void>.delayed(const Duration(milliseconds: 200));
          sink.attach(upload.body);
          await sink.ended;
          return const ApiReply(200, {});
        },
      );
      final data = patternOf(2 * mib, seed: 7);

      final result = await bench.post(
        contextOf(client),
        chunked(data),
        data.length,
      );

      expect(describe(result), 'answered 200 complete');
      expect(sink.bytes.toBytes(), orderedEquals(data));
      expect(sink.dones, 1);
    });

    test(
      'resume before listen does not start the body: nothing is lost',
      () async {
        final sink = UploadSink();
        final bench = await UploadBench.start(
          pairedWith: [client],
          handle: (upload) async {
            upload.body.resume();
            upload.body.resume();
            await Future<void>.delayed(const Duration(milliseconds: 200));
            sink.attach(upload.body);
            await sink.ended;
            return const ApiReply(200, {});
          },
        );
        final data = patternOf(300000, seed: 3);

        final result = await bench.post(
          contextOf(client),
          chunked(data),
          data.length,
        );

        expect(describe(result), 'answered 200 complete');
        expect(sink.bytes.toBytes(), orderedEquals(data));
      },
    );

    test('pause and resume while streaming keep every byte in order', () async {
      final received = BytesBuilder();
      final ended = Completer<void>();
      var pauses = 0;
      final bench = await UploadBench.start(
        pairedWith: [client],
        handle: (upload) async {
          upload.body.listen(
            onData: (chunk) {
              received.add(chunk);
              if (pauses < 3) {
                pauses++;
                upload.body.pause();
                Timer(const Duration(milliseconds: 100), upload.body.resume);
              }
            },
            onDone: ended.complete,
            onError: (Object _) => ended.complete(),
          );
          await ended.future;
          return const ApiReply(200, {});
        },
      );
      final data = patternOf(1 * mib, seed: 11);

      final result = await bench.post(
        contextOf(client),
        chunked(data),
        data.length,
      );

      expect(describe(result), 'answered 200 complete');
      expect(pauses, 3);
      expect(received.toBytes(), orderedEquals(data));
    });
  });

  group('UploadBody.listen gives a single terminal notice', () {
    test('a complete body gives onDone once and onError never', () async {
      final sink = UploadSink();
      final bench = await UploadBench.start(
        pairedWith: [client],
        handle: (upload) async {
          sink.attach(upload.body);
          await sink.ended;
          return const ApiReply(200, {});
        },
      );

      await bench.post(contextOf(client), chunked(patternOf(5000)), 5000);
      await Future<void>.delayed(settleTime);

      expect(sink.dones, 1);
      expect(sink.errors, 0);
    });

    test(
      'a client that vanishes mid body gives exactly one terminal notice',
      () async {
        final sink = UploadSink();
        final bench = await UploadBench.start(
          pairedWith: [client],
          handle: (upload) async {
            upload.keepAlive();
            sink.attach(upload.body);
            await sink.ended;
            return const ApiReply(200, {});
          },
        );
        final raw = await bench.raw(contextOf(client));

        raw.write([...uploadHead(contentLength: 1000), ...patternOf(100)]);
        await until(() => sink.bytes.length >= 100);
        await raw.socket.close();
        raw.socket.destroy();
        await sink.ended.timeout(waitLimit);
        await Future<void>.delayed(settleTime);

        expect(sink.terminals, 1);
        expect(sink.bytes.length, 100);
      },
    );
  });

  group('E41 / RF-216 [SEG]: upload routes are only for paired devices', () {
    test('without a client certificate the answer is 401 and the route is '
        'never called', () async {
      final bench = await UploadBench.start(pairedWith: [client]);

      final result = await bench.post(
        client.clientContext(),
        chunked(patternOf(100)),
        100,
      );

      expect(result, isA<StreamPostAnswered>());
      final response = (result as StreamPostAnswered).response;
      expect(response.status, 401);
      expect(jsonDecode(utf8.decode(response.body)), {'error': 'unauthorized'});
      await Future<void>.delayed(settleTime);
      expect(bench.uploads, isEmpty);
    });

    test('a certificate that is not paired is cut in the handshake and the '
        'route is never called', () async {
      final bench = await UploadBench.start(pairedWith: [client]);

      final result = await bench.post(
        contextOf(stranger),
        chunked(patternOf(100)),
        100,
      );

      expect(result, isA<StreamPostFailed>());
      expect(
        (result as StreamPostFailed).failure,
        isIn([
          StreamPostFailure.notConnected,
          StreamPostFailure.connectionLost,
        ]),
      );
      await Future<void>.delayed(settleTime);
      expect(bench.uploads, isEmpty);
    });

    test(
      'control: the paired client with its certificate reaches the route',
      () async {
        final sink = UploadSink();
        final bench = await UploadBench.start(
          pairedWith: [client],
          handle: (upload) async {
            sink.attach(upload.body);
            await sink.ended;
            return const ApiReply(200, {});
          },
        );

        final result = await bench.post(
          contextOf(client),
          chunked(patternOf(100)),
          100,
        );

        expect(describe(result), 'answered 200 complete');
        expect(bench.uploads, hasLength(1));
      },
    );

    test(
      'a GET on the upload path is 405 and never reaches the route',
      () async {
        final bench = await UploadBench.start(pairedWith: [client]);
        final raw = await bench.raw(contextOf(client));

        raw.write(httpRequest('GET', uploadPath, headers: uploadHeaders));
        final reply = await raw.reply();

        expect(reply?.status, 405);
        expect(bench.uploads, isEmpty);
      },
    );

    test('the route limit answers 429 without calling the route', () async {
      final sink = UploadSink();
      final bench = await UploadBench.start(
        pairedWith: [client],
        limit: const RouteLimit(
          maxPerWindow: 1,
          window: Duration(minutes: 1),
          block: Duration(minutes: 1),
        ),
        handle: (upload) async {
          sink.attach(upload.body);
          await sink.ended;
          return const ApiReply(200, {});
        },
      );

      final first = await bench.post(
        contextOf(client),
        chunked(patternOf(10)),
        10,
      );
      final second = await bench.post(
        contextOf(client),
        chunked(patternOf(10)),
        10,
      );

      expect(describe(first), 'answered 200 complete');
      expect(describe(second), 'answered 429 complete');
      expect(bench.uploads, hasLength(1));
    });

    test('the presented permit never appears in an answer or a log, whatever '
        'the failure', () async {
      final bench = await UploadBench.start(
        pairedWith: [client],
        limit: const RouteLimit(
          maxPerWindow: 1,
          window: Duration(minutes: 1),
          block: Duration(minutes: 1),
        ),
        handle: (upload) async =>
            throw StateError(upload.headers[TransferHeaders.permit]!),
      );
      final texts = <String>[];

      Future<void> rawExchange(SecurityContext context, List<int> bytes) async {
        final raw = await bench.raw(context);
        raw.write(bytes);
        try {
          await raw.closed.timeout(waitLimit);
        } on TimeoutException {
          return;
        }
        texts.add(latin1.decode(raw.received));
      }

      final body = patternOf(64);
      await rawExchange(client.clientContext(), [
        ...uploadHead(contentLength: body.length),
        ...body,
      ]);
      await rawExchange(
        contextOf(client),
        httpRequest('GET', uploadPath, headers: uploadHeaders),
      );
      await rawExchange(contextOf(client), [
        ...uploadHead(contentLength: body.length),
        ...body,
      ]);
      await rawExchange(contextOf(client), [
        ...uploadHead(contentLength: body.length),
        ...body,
      ]);
      await Future<void>.delayed(settleTime);

      expect(texts.where((t) => t.contains(' 401 ')), isNotEmpty);
      expect(texts.where((t) => t.contains(' 405 ')), isNotEmpty);
      expect(texts.where((t) => t.contains(' 429 ')), isNotEmpty);
      expect(bench.uploads, hasLength(1));
      expect(bench.logs, contains('upload route failed: StateError'));
      for (final text in [...texts, ...bench.logs]) {
        expect(text, isNot(contains(presentedValue)));
      }
      expect(bench.uploads.single.toString(), isNot(contains(presentedValue)));
    });
  });

  group('[SEG] RF-165: bytes beyond the announced length are cut', () {
    test(
      'a raw client that sends more than its Content-Length: the route '
      'gets exactly the announced bytes and one onDone, and only one call',
      () async {
        final sink = UploadSink();
        final bench = await UploadBench.start(
          pairedWith: [client],
          handle: (upload) async {
            sink.attach(upload.body);
            await sink.ended;
            return const ApiReply(200, {});
          },
        );
        final raw = await bench.raw(contextOf(client));
        final announced = patternOf(100, seed: 1);
        final extra = patternOf(5000, seed: 2);

        raw.write([...uploadHead(contentLength: 100), ...announced, ...extra]);
        await sink.ended.timeout(waitLimit);
        await raw.closed.timeout(waitLimit);
        await Future<void>.delayed(settleTime);

        expect(sink.bytes.toBytes(), announced);
        expect(sink.dones, 1);
        expect(sink.errors, 0);
        expect(bench.uploads, hasLength(1));
      },
    );
  });

  group('E40: the relaxed deadline of an upload', () {
    test('three keepAlive at once: two give true and the third false; once '
        'they end, the slots are free again', () async {
      final gate = Completer<void>();
      final answers = <bool>[];
      final bench = await UploadBench.start(
        pairedWith: [client],
        handle: (upload) async {
          answers.add(upload.keepAlive());
          await gate.future;
          final sink = UploadSink()..attach(upload.body);
          await sink.ended;
          return const ApiReply(200, {});
        },
      );

      final pending = [
        for (var i = 0; i < 3; i++)
          bench.post(contextOf(client), chunked(patternOf(5)), 5),
      ];
      await until(() => answers.length == 3);

      expect(answers.where((a) => a), hasLength(2));
      expect(answers.where((a) => !a), hasLength(1));
      gate.complete();
      final results = await Future.wait(pending);
      expect(results.map(describe), everyElement('answered 200 complete'));

      answers.clear();
      final again = await Future.wait([
        for (var i = 0; i < 2; i++)
          bench.post(contextOf(client), chunked(patternOf(5)), 5),
      ]);
      expect(again.map(describe), everyElement('answered 200 complete'));
      expect(answers, [true, true]);
    });

    test('a second keepAlive on the same connection gives false and does not '
        'take another slot', () async {
      final gate = Completer<void>();
      final answers = <List<bool>>[];
      final bench = await UploadBench.start(
        pairedWith: [client],
        handle: (upload) async {
          answers.add([upload.keepAlive(), upload.keepAlive()]);
          await gate.future;
          final sink = UploadSink()..attach(upload.body);
          await sink.ended;
          return const ApiReply(200, {});
        },
      );

      final pending = [
        for (var i = 0; i < 2; i++)
          bench.post(contextOf(client), chunked(patternOf(5)), 5),
      ];
      await until(() => answers.length == 2);
      gate.complete();
      await Future.wait(pending);

      expect(answers, [
        [true, false],
        [true, false],
      ]);
    });

    Future<void> cutWhileStreaming(
      Future<void> Function(UploadBench bench, ApiUpload upload) cut,
    ) async {
      final sink = UploadSink();
      var undelivered = 0;
      late final UploadBench bench;
      bench = await UploadBench.start(
        pairedWith: [client],
        handle: (upload) async {
          upload.keepAlive();
          sink.attach(upload.body);
          await until(() => sink.bytes.length > 0);
          await cut(bench, upload);
          await sink.ended.timeout(waitLimit);
          return ApiReply(200, const {}, onUndelivered: () => undelivered++);
        },
      );
      final stopwatch = Stopwatch()..start();

      final result = await bench.post(
        contextOf(client),
        slowChunks(50, const Duration(milliseconds: 100)),
        500,
      );

      expect(describe(result), 'failed connectionLost');
      expect(stopwatch.elapsed, lessThan(const Duration(seconds: 3)));
      await Future<void>.delayed(settleTime);
      expect(sink.terminals, 1);
      expect(sink.bytes.length, lessThan(500));
    }

    test('cut() closes a relaxed connection at once', () async {
      await cutWhileStreaming((_, upload) async => upload.cut());
    });

    test('unpairing the client drops its relaxed upload at once '
        '(dropConnections)', () async {
      await cutWhileStreaming((bench, _) async {
        await bench.paired.replaceAll([]);
        await bench.server.rebuildTrust();
      });
    });

    test('losing the interface drops a relaxed upload at once', () async {
      await cutWhileStreaming((bench, _) => bench.server.syncInterfaces([]));
    });

    test('closing the server drops a relaxed upload at once', () async {
      await cutWhileStreaming((bench, _) => bench.server.close());
    });

    test('a relaxed upload of another paired device survives the unpairing '
        'of a third one', () async {
      final other = DeviceIdentity.generate();
      final sink = UploadSink();
      final started = Completer<void>();
      late final UploadBench bench;
      bench = await UploadBench.start(
        pairedWith: [client, other],
        handle: (upload) async {
          upload.keepAlive();
          sink.attach(upload.body);
          if (!started.isCompleted) started.complete();
          await sink.ended;
          return const ApiReply(200, {});
        },
      );

      final pending = bench.post(
        contextOf(client),
        slowChunks(10, const Duration(milliseconds: 100)),
        100,
      );
      await started.future.timeout(waitLimit);
      await bench.paired.replaceAll([pairedDeviceOf(client)]);
      await bench.server.rebuildTrust();

      expect(describe(await pending), 'answered 200 complete');
      expect(sink.bytes.length, 100);
    });
  });

  group('E44: upload route definitions', () {
    ApiServer build({
      List<ApiRoute> routes = const [],
      required List<ApiUploadRoute> uploadRoutes,
    }) {
      final identity = DeviceIdentity.generate();
      return ApiServer(
        identity: identity,
        paired: PairedDevicesStore(
          JsonFileStore(File('never-written.json')),
          ownerFingerprint: identity.fingerprint,
        ),
        routes: routes,
        uploadRoutes: uploadRoutes,
        selfInfo: () => selfInfoOf(identity),
        onRegistered: (_, _, _) {},
      );
    }

    ApiUploadRoute upload(String path) => ApiUploadRoute(
      path: path,
      handle: (_) async => const ApiReply(200, {}),
    );

    test('an upload route that repeats a JSON route is an ArgumentError', () {
      expect(
        () => build(
          routes: [
            ApiRoute(
              path: uploadPath,
              access: RouteAccess.paired,
              handle: (_) async => const ApiReply(200, {}),
            ),
          ],
          uploadRoutes: [upload(uploadPath)],
        ),
        throwsArgumentError,
      );
    });

    test('two upload routes with the same path are an ArgumentError', () {
      expect(
        () => build(uploadRoutes: [upload(uploadPath), upload(uploadPath)]),
        throwsArgumentError,
      );
    });

    for (final path in ApiPaths.anonymous) {
      test(
        'an upload route on the anonymous path $path is an ArgumentError',
        () {
          expect(
            () => build(uploadRoutes: [upload(path)]),
            throwsArgumentError,
          );
        },
      );
    }

    for (final path in ['/upload', '/api/other/v1/upload', apiPrefix]) {
      test('an upload route outside the API prefix ($path) is an '
          'ArgumentError', () {
        expect(() => build(uploadRoutes: [upload(path)]), throwsArgumentError);
      });
    }

    test('control: one upload route next to the JSON transfer routes is '
        'accepted', () {
      final server = build(
        routes: [
          ApiRoute(
            path: jsonPath,
            access: RouteAccess.paired,
            handle: (_) async => const ApiReply(200, {}),
          ),
        ],
        uploadRoutes: [upload(uploadPath)],
      );

      expect(server.uploadRoutes.map((r) => r.path), [uploadPath]);
      expect(
        () => server.uploadRoutes.add(upload('$apiPrefix/x')),
        throwsUnsupportedError,
      );
    });
  });

  group('E46: early answer with the body still pending (plan, point 28)', () {
    Future<UploadBench> refusing(void Function() onUndelivered) =>
        UploadBench.start(
          pairedWith: [client],
          handle: (_) async =>
              ApiReply(403, forbiddenBody, onUndelivered: onUndelivered),
        );

    test('10 KiB, 50 times in a row: always Answered(403, bodyComplete: true), '
        'nothing written to disk', () async {
      var undelivered = 0;
      final bench = await refusing(() => undelivered++);
      final outcomes = <String>[];

      for (var i = 0; i < 50; i++) {
        final result = await bench.post(
          contextOf(client),
          chunked(patternOf(10 * kib, seed: i)),
          10 * kib,
        );
        outcomes.add(describe(result));
        if (result is StreamPostAnswered) {
          expect(jsonDecode(utf8.decode(result.response.body)), forbiddenBody);
        }
      }
      await Future<void>.delayed(settleTime);

      expect(outcomes, everyElement('answered 403 complete'));
      expect(bench.uploads, hasLength(50));
      expect(undelivered, 0);
      expect(bench.files(), ['paired.json']);
    }, timeout: const Timeout(Duration(minutes: 2)));

    test('5 MiB, 50 times in a row: always Answered(403, bodyComplete: '
        'false), never connectionLost, nothing written to disk', () async {
      var undelivered = 0;
      final bench = await refusing(() => undelivered++);
      final outcomes = <String>[];

      for (var i = 0; i < 50; i++) {
        final result = await bench.post(
          contextOf(client),
          chunked(patternOf(5 * mib, seed: i)),
          5 * mib,
        );
        outcomes.add(describe(result));
        if (result is StreamPostAnswered) {
          expect(jsonDecode(utf8.decode(result.response.body)), forbiddenBody);
        }
      }
      await Future<void>.delayed(settleTime);

      expect(outcomes, everyElement('answered 403 partial'));
      expect(bench.uploads, hasLength(50));
      expect(undelivered, 0);
      expect(bench.files(), ['paired.json']);
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('exactly 64 KiB announced: the server drains it all before '
        'answering, so the body is complete', () async {
      final bench = await refusing(() {});

      final result = await bench.post(
        contextOf(client),
        chunked(patternOf(Limits.maxDiscardedUploadBytes)),
        Limits.maxDiscardedUploadBytes,
      );

      expect(describe(result), 'answered 403 complete');
    });

    test('64 KiB + 1 announced: the client still gets the 403', () async {
      final bench = await refusing(() {});

      final result = await bench.post(
        contextOf(client),
        chunked(patternOf(Limits.maxDiscardedUploadBytes + 1)),
        Limits.maxDiscardedUploadBytes + 1,
      );

      expect(result, isA<StreamPostAnswered>());
      expect((result as StreamPostAnswered).response.status, 403);
    });

    for (final (name, announced, sent) in [
      ('10 KiB sent whole', 10 * kib, 10 * kib),
      ('5 MiB announced, 64 KiB sent and held', 5 * mib, 64 * kib),
      ('1000 bytes announced, 10 sent and held', 1000, 10),
    ]) {
      test('raw client, $name: 403 with Connection: close and the socket is '
          'closed by the server within 2 s', () async {
        final bench = await refusing(() {});
        final raw = await bench.raw(contextOf(client));
        final stopwatch = Stopwatch()..start();

        raw.write([
          ...uploadHead(contentLength: announced),
          ...patternOf(sent),
        ]);
        final reply = await raw.reply(limit: const Duration(seconds: 3));

        expect(reply?.status, 403);
        expect(reply!.header('connection'), 'close');
        expect(reply.json, forbiddenBody);
        expect(stopwatch.elapsed, lessThan(shortWait));
      });
    }
  });

  group('ApiReply.onUndelivered (plan, v2 point 8)', () {
    test('a JSON answer that reaches the client never calls it', () async {
      var undelivered = 0;
      final bench = await UploadBench.start(
        pairedWith: [client],
        routes: [
          ApiRoute(
            path: jsonPath,
            access: RouteAccess.paired,
            handle: (_) async => ApiReply(200, const {
              'ok': true,
            }, onUndelivered: () => undelivered++),
          ),
        ],
      );
      final raw = await bench.raw(contextOf(client));

      raw.write(httpRequest('POST', jsonPath, body: jsonBody({})));
      final reply = await raw.reply();
      await Future<void>.delayed(settleTime);

      expect(reply?.status, 200);
      expect(undelivered, 0);
    });

    final departures = <String, Future<void> Function(UploadBench, TlsClient)>{
      'destroys its socket': (_, raw) async => raw.socket.destroy(),
      'closes only its writing side': (_, raw) => raw.socket.close(),
      'is unpaired and dropped by the server': (bench, _) async {
        await bench.paired.replaceAll([]);
        await bench.server.rebuildTrust();
      },
    };

    departures.forEach((name, depart) {
      test('RF-233: a JSON answer for a client that $name before the answer '
          'calls it exactly once', () async {
        var undelivered = 0;
        var called = 0;
        final gate = Completer<void>();
        final bench = await UploadBench.start(
          pairedWith: [client],
          routes: [
            ApiRoute(
              path: jsonPath,
              access: RouteAccess.paired,
              handle: (_) async {
                called++;
                await gate.future;
                return ApiReply(200, const {
                  'ok': true,
                }, onUndelivered: () => undelivered++);
              },
            ),
          ],
        );
        final raw = await bench.raw(contextOf(client));

        raw.write(httpRequest('POST', jsonPath, body: jsonBody({})));
        await until(() => called == 1);
        await depart(bench, raw);
        await Future<void>.delayed(settleTime);
        gate.complete();
        await until(
          () => undelivered > 0,
          limit: const Duration(seconds: 3),
        ).catchError((Object _) {});
        await Future<void>.delayed(settleTime);

        expect(undelivered, 1);
      });
    });

    test('an upload answer after cut() calls it exactly once', () async {
      var undelivered = 0;
      final bench = await UploadBench.start(
        pairedWith: [client],
        handle: (upload) async {
          upload.cut();
          await Future<void>.delayed(const Duration(milliseconds: 100));
          return ApiReply(
            403,
            forbiddenBody,
            onUndelivered: () => undelivered++,
          );
        },
      );

      final result = await bench.post(
        contextOf(client),
        chunked(patternOf(10)),
        10,
      );
      await until(
        () => undelivered > 0,
        limit: const Duration(seconds: 3),
      ).catchError((Object _) {});
      await Future<void>.delayed(settleTime);

      expect(describe(result), 'failed connectionLost');
      expect(undelivered, 1);
    });
  });

  group('back pressure of a paused upload (plan, point 58)', () {
    Stream<List<int>> endless() async* {
      final block = patternOf(64 * kib);
      while (true) {
        yield block;
      }
    }

    for (final listens in [false, true]) {
      test(
        listens
            ? 'a route that listens and then pauses: the client stalls '
                  'after a bounded amount, far below what it offers'
            : 'a route that never listens: the client stalls after a '
                  'bounded amount, far below what it offers',
        () async {
          final gate = Completer<void>();
          var received = 0;
          final bench = await UploadBench.start(
            pairedWith: [client],
            handle: (upload) async {
              upload.keepAlive();
              if (listens) {
                upload.body.listen(
                  onData: (chunk) {
                    received += chunk.length;
                    upload.body.pause();
                  },
                  onDone: () {},
                  onError: (Object _) {},
                );
              }
              await gate.future;
              return const ApiReply(200, {});
            },
          );
          addTearDown(() {
            if (!gate.isCompleted) gate.complete();
          });

          final result = await bench.post(
            contextOf(client),
            endless(),
            1 << 40,
            idle: const Duration(milliseconds: 800),
          );

          expect(describe(result), 'failed stalled');
          expect((result as StreamPostFailed).sent, lessThan(4 * mib));
          expect(received, lessThanOrEqualTo(64 * kib));
          if (listens) expect(received, greaterThan(0));
        },
      );
    }
  });

  group('a failing upload route', () {
    test('an exception cuts the connection without an answer and only its '
        'type is logged', () async {
      final bench = await UploadBench.start(
        pairedWith: [client],
        handle: (_) async => throw StateError('route detail $presentedValue'),
      );

      final result = await bench.post(
        contextOf(client),
        chunked(patternOf(100)),
        100,
      );
      await Future<void>.delayed(settleTime);

      expect(describe(result), 'failed connectionLost');
      expect(bench.logs, contains('upload route failed: StateError'));
      expect(bench.logs.join('\n'), isNot(contains('route detail')));
      expect(bench.logs.join('\n'), isNot(contains(presentedValue)));
    });

    test('the server keeps serving uploads after a route exception', () async {
      var fail = true;
      final bench = await UploadBench.start(
        pairedWith: [client],
        handle: (upload) async {
          if (fail) {
            fail = false;
            throw StateError('once');
          }
          final sink = UploadSink()..attach(upload.body);
          await sink.ended;
          return const ApiReply(200, {});
        },
      );

      final first = await bench.post(
        contextOf(client),
        chunked(patternOf(10)),
        10,
      );
      final second = await bench.post(
        contextOf(client),
        chunked(patternOf(10)),
        10,
      );

      expect(describe(first), 'failed connectionLost');
      expect(describe(second), 'answered 200 complete');
    });
  });
}
