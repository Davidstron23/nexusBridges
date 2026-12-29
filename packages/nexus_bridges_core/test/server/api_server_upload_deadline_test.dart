import 'dart:async';
import 'dart:convert';

import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/server/server.dart';
import 'package:nexus_bridges_core/src/transport/transport.dart';
import 'package:test/test.dart';

import 'api_server_harness.dart';
import 'api_server_upload_harness.dart';

void main() {
  setUpAll(prepareUploadIdentities);

  group('E40: the relaxed deadline of an upload', () {
    test(
      'keepAlive with a chunk every 2 s for 16 s completes; the same upload '
      'without keepAlive and a slow JSON body are both cut at 10 s',
      () async {
        final sinks = <String, UploadSink>{};
        final bench = await UploadBench.start(
          pairedWith: [client],
          routes: [
            ApiRoute(
              path: jsonPath,
              access: RouteAccess.paired,
              handle: (_) async => const ApiReply(200, {}),
            ),
          ],
          handle: (upload) async {
            final name = upload.headers[TransferHeaders.transfer]!;
            if (name == relaxedValue) upload.keepAlive();
            final sink = sinks[name] = UploadSink();
            sink.attach(upload.body);
            await sink.ended;
            return const ApiReply(200, {'state': 'saved'});
          },
        );
        const every = Duration(seconds: 2);

        Future<(StreamPostResult, Duration)> timed(String transfer) async {
          final stopwatch = Stopwatch()..start();
          final result = await bench.post(
            contextOf(client),
            slowChunks(8, every),
            80,
            headers: {TransferHeaders.transfer: transfer},
            idle: const Duration(seconds: 20),
          );
          return (result, stopwatch.elapsed);
        }

        Future<(bool, Duration)> slowJson() async {
          final stopwatch = Stopwatch()..start();
          final raw = await bench.raw(contextOf(client));
          raw.write(
            httpRequest('POST', jsonPath, headers: {'content-length': '80'}),
          );
          for (var i = 0; i < 8 && !raw.isClosed; i++) {
            await Future<void>.delayed(every);
            raw.write(utf8.encode('          '));
          }
          await raw.closed.timeout(const Duration(seconds: 30));
          final reply = Reply.parse(raw.received);
          return (reply?.status == 200, stopwatch.elapsed);
        }

        final relaxed = timed(relaxedValue);
        final strict = timed(transferValue);
        final json = slowJson();

        final (relaxedResult, relaxedTime) = await relaxed;
        final (strictResult, strictTime) = await strict;
        final (jsonAnswered, jsonTime) = await json;

        expect(describe(relaxedResult), 'answered 200 complete');
        expect(relaxedTime, greaterThan(const Duration(seconds: 15)));
        expect(sinks[relaxedValue]!.bytes.length, 80);
        expect(describe(strictResult), 'failed connectionLost');
        expect(strictTime, greaterThan(const Duration(milliseconds: 9500)));
        expect(strictTime, lessThan(const Duration(seconds: 13)));
        expect(jsonAnswered, isFalse);
        expect(jsonTime, greaterThan(const Duration(milliseconds: 9500)));
        expect(jsonTime, lessThan(const Duration(seconds: 13)));
      },
      timeout: const Timeout(Duration(seconds: 60)),
    );
  });
}
