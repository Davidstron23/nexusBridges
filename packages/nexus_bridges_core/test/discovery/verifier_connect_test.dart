import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:test/test.dart';

import '../server/api_server_harness.dart';

const String _connectAccountingScript = r'''
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:nexus_bridges_core/src/discovery/discovery.dart';
import 'package:nexus_bridges_core/src/identity/identity.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';

Future<void> main(List<String> args) async {
  final commands = StreamIterator(
    stdin.transform(utf8.decoder).transform(const LineSplitter()),
  );
  const long = Duration(seconds: 10);
  const settle = Duration(milliseconds: 300);
  final identity = DeviceIdentity.generate();
  final verifier = DeviceVerifier(identity: identity);
  final self = DeviceInfo(
    name: 'Child',
    fingerprint: identity.fingerprint,
    port: 40000,
    protocol: protocolVersion,
    deviceType: DeviceType.desktop,
  );
  Future<DeviceInfo?> register(
    int port,
    Duration timeout, [
    AbortSignal? abort,
  ]) => verifier.register(
    address: InternetAddress.loopbackIPv4,
    port: port,
    expectedFingerprint: null,
    self: self,
    timeout: timeout,
    abort: abort,
  );

  final controls = <Future<DeviceInfo?>>[];
  stdout.writeln(pid);
  while (await commands.moveNext()) {
    final words = commands.current.split(' ');
    if (words.first == 'end') break;
    final target = int.parse(words[1]);
    controls.add(register(int.parse(words[2]), long));
    if (words.first == 'abort') {
      final signal = AbortSignal();
      final pending = register(target, long, signal);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      signal.abort();
      final result = await pending;
      await Future<void>.delayed(settle);
      stdout.writeln('settled $result ${signal.listenerCount}');
    } else {
      final result = await register(target, settle);
      await Future<void>.delayed(settle);
      stdout.writeln('settled $result');
    }
  }
  await commands.cancel();
  final results = await Future.wait(controls);
  stdout.writeln('controls ${results.every((r) => r == null)}');
}
''';

Future<List<int>> _synSent(int owner, List<int> remotePorts) async {
  final result = await Process.run('netstat', ['-ano', '-p', 'TCP']);
  final rows = '${result.stdout}'
      .split('\n')
      .map((line) => line.trim().split(RegExp(r'\s+')))
      .where(
        (cells) =>
            cells.length == 5 &&
            cells[0] == 'TCP' &&
            cells[3] == 'SYN_SENT' &&
            cells[4] == '$owner',
      )
      .toList();
  return [
    for (final port in remotePorts)
      rows.where((cells) => cells[2].endsWith(':$port')).length,
  ];
}

Future<List<int>> _closedPorts(int count) async {
  final ports = <int>{};
  while (ports.length < count) {
    ports.add(await freePort());
  }
  return ports.toList();
}

void main() {
  group('the TCP connect is cut too (plan v2.11 point 4, SEC-06)', () {
    late Directory dir;
    late String program;

    setUpAll(() async {
      final packageConfig = await Isolate.packageConfig;
      expect(packageConfig, isNotNull);
      dir = await Directory.systemTemp.createTemp('nexus_verifier_');
      final base = '${dir.path}${Platform.pathSeparator}connect_accounting';
      final script = File('$base.dart');
      await script.writeAsString(_connectAccountingScript);
      program = '$base.dill';
      final compiled = await Process.run(Platform.resolvedExecutable, [
        'compile',
        'kernel',
        '--packages=${packageConfig!.toFilePath()}',
        '--output=$program',
        script.path,
      ]);
      expect(compiled.exitCode, 0, reason: '${compiled.stderr}');
    });

    tearDownAll(() => dir.delete(recursive: true));

    Future<void> expectNoSynSentLeft(String mode, String settled) async {
      final process = await Process.start(Platform.resolvedExecutable, [
        program,
      ]);
      addTearDown(process.kill);
      final stderr = process.stderr.transform(utf8.decoder).join();
      final lines = StreamIterator(
        process.stdout.transform(utf8.decoder).transform(const LineSplitter()),
      );
      Future<String> next({
        Duration limit = const Duration(seconds: 60),
      }) async {
        final more = await lines.moveNext().timeout(limit);
        if (!more) fail('the child ended early: ${await stderr}');
        return lines.current;
      }

      final childPid = int.parse(await next(limit: const Duration(minutes: 4)));
      var conclusive = false;
      for (var attempt = 0; attempt < 10 && !conclusive; attempt++) {
        final [target, reference] = await _closedPorts(2);
        process.stdin.writeln('$mode $target $reference');

        expect(await next(), settled);
        final [atTarget, atReference] = await _synSent(childPid, [
          target,
          reference,
        ]);
        expect(atTarget, 0, reason: 'attempt $attempt');
        conclusive = atReference == 1;
      }
      process.stdin.writeln('end');

      expect(
        conclusive,
        isTrue,
        reason: 'the check ran while Windows still retried a closed port',
      );
      expect(await next(), 'controls true');
      expect(
        await process.exitCode.timeout(const Duration(seconds: 30)),
        0,
        reason: await stderr,
      );
    }

    test(
      'aborting a register while Windows still retries the connect to a '
      'closed port leaves no SYN_SENT of the process 300 ms later, and the '
      'process ends on its own',
      () => expectNoSynSentLeft('abort', 'settled null 0'),
      timeout: const Timeout(Duration(minutes: 6)),
      testOn: 'windows',
    );

    test(
      'a register whose 300 ms deadline expires during the connect to a '
      'closed port leaves no SYN_SENT of the process 300 ms later, and the '
      'process ends on its own',
      () => expectNoSynSentLeft('deadline', 'settled null'),
      timeout: const Timeout(Duration(minutes: 6)),
      testOn: 'windows',
    );
  });
}
