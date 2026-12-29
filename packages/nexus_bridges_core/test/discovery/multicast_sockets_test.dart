import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:test/test.dart';

import '../support/infra.dart';

const Timeout _childTimeout = Timeout(Duration(minutes: 6));

const String _socketAccountingScript = r'''
import 'dart:async';
import 'dart:io';

import 'package:nexus_bridges_core/src/discovery/multicast.dart';
import 'package:nexus_bridges_core/src/network/network.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';

Future<int> udpSockets() async {
  final result = await Process.run('netstat', ['-ano', '-p', 'UDP']);
  final own = '$pid';
  return '${result.stdout}'
      .split('\n')
      .map((line) => line.trim().split(RegExp(r'\s+')))
      .where((cells) => cells.first == 'UDP' && cells.last == own)
      .length;
}

Future<void> main(List<String> args) async {
  final port = int.parse(args.single);
  final all = await NetworkInterface.list(includeLoopback: true);
  final name = all
      .firstWhere((i) => i.addresses.any((a) => a.address == '127.0.0.1'))
      .name;
  ActiveInterface iface(String address) => ActiveInterface(
    id: 'loopback#$address',
    adapterId: 'loopback',
    friendlyName: name,
    subnet: Ipv4Subnet(InternetAddress(address), 8),
  );
  final a = iface('127.0.0.1');
  final b = iface('127.0.0.2');
  final hello = Announcement(
    AnnouncementKind.hello,
    DeviceInfo(
      name: 'child',
      fingerprint: 'A' * 64,
      port: port,
      protocol: protocolVersion,
      deviceType: DeviceType.desktop,
    ),
  );
  final channel = MulticastChannel(port: port);
  final arrived = Completer<void>();
  channel.incoming.listen((_) {
    if (!arrived.isCompleted) arrived.complete();
  });
  final base = await udpSockets();
  Future<void> report(String step) async {
    print('$step ${await udpSockets() - base}');
  }

  await channel.syncInterfaces([a]);
  channel.send(hello, a);
  await report('closed');
  await channel.open();
  await report('open');
  await channel.open();
  await report('open-again');
  await channel.syncInterfaces([a]);
  await report('one');
  await channel.syncInterfaces([a]);
  await report('one-again');
  await channel.syncInterfaces([a, b]);
  await report('two');
  await channel.syncInterfaces([b]);
  await report('removed');
  await channel.syncInterfaces([]);
  await report('empty');
  await channel.syncInterfaces([a]);
  channel.send(hello, a);
  await arrived.future.timeout(const Duration(seconds: 5));
  print('received');
  await channel.close();
  await report('closed-again');
  await channel.syncInterfaces([a]);
  channel.send(hello, a);
  await report('after-close');
  await channel.open();
  await channel.syncInterfaces([a, b]);
  await channel.close();
  await report('reopened-and-closed');
}
''';

Future<Directory> _scriptDir() async {
  final dir = await Directory.systemTemp.createTemp('nexus_multicast_');
  addTearDown(() => dir.delete(recursive: true));
  return dir;
}

void main() {
  group('sockets', () {
    test(
      'a process that uses the channel holds exactly one receiving socket '
      'plus one per active interface, nothing while closed, and ends on '
      'its own after close()',
      () async {
        final packageConfig = await Isolate.packageConfig;
        expect(packageConfig, isNotNull);
        final dir = await _scriptDir();
        final script = File(
          '${dir.path}${Platform.pathSeparator}socket_accounting.dart',
        );
        await script.writeAsString(_socketAccountingScript);
        final process = await Process.start(Platform.resolvedExecutable, [
          '--packages=${packageConfig!.toFilePath()}',
          script.path,
          '${await pickPort(udp: [InternetAddress.anyIPv4])}',
        ]);
        addTearDown(process.kill);
        final stdoutLines = process.stdout
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .toList();
        final stderrText = process.stderr.transform(utf8.decoder).join();

        final exitCode = await process.exitCode.timeout(
          const Duration(minutes: 4),
        );

        expect(exitCode, 0, reason: await stderrText);
        expect(await stdoutLines, [
          'closed 0',
          'open 1',
          'open-again 1',
          'one 2',
          'one-again 2',
          'two 3',
          'removed 2',
          'empty 1',
          'received',
          'closed-again 0',
          'after-close 0',
          'reopened-and-closed 0',
        ]);
      },
      timeout: _childTimeout,
      testOn: 'windows',
    );
  });
}
