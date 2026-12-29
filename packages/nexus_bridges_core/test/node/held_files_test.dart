@TestOn('windows')
library;

import 'dart:io';

import 'package:nexus_bridges_core/src/browse/browse.dart';
import 'package:nexus_bridges_core/src/network/network.dart';
import 'package:nexus_bridges_core/src/node/node_state.dart';
import 'package:nexus_bridges_core/src/pairing/pairing.dart';
import 'package:nexus_bridges_core/src/storage/storage.dart';
import 'package:test/test.dart';

import 'pairing_nodes_harness.dart' show homeNetwork;
import 'transfer_nodes_harness.dart';

Future<RandomAccessFile> hold(File file) async {
  final handle = await file.open(mode: FileMode.append);
  await handle.lock(FileLock.exclusive);
  return handle;
}

Future<void> release(RandomAccessFile handle) async {
  await handle.unlock();
  await handle.close();
}

List<String> copiesOf(TransferNode node, String name) => [
  for (final entity in Directory(node.dataPath).listSync())
    if (entity.uri.pathSegments.last.startsWith('$name.'))
      entity.uri.pathSegments.last,
];

Future<(TransferNode, TransferNode, File, File)> seeded() async {
  final (a, b) = await transferNodes();
  final docs = '${b.base}\\docs';
  Directory(docs).createSync();
  b.picker.nextFolder = docs;
  expect(await b.node.addShare(a.fingerprint), isA<ShareAdded>());
  b.node.setAlias(a.fingerprint, 'Portátil');
  final notes = File('${b.dataPath}\\peers.json');
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!notes.existsSync() || !notes.readAsStringSync().contains('Port')) {
    if (DateTime.now().isAfter(deadline)) fail('the alias was not saved');
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
  return (a, b, File('${b.dataPath}\\shares.json'), notes);
}

void main() {
  test('a file held for a moment is still read', () async {
    final dir = await Directory.systemTemp.createTemp('nexus_held_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}\\x.json');
    await JsonFileStore(file).write({'version': 1});
    final handle = await hold(file);
    final reading = JsonFileStore(file).readVersioned(1);
    await Future<void>.delayed(const Duration(milliseconds: 60));
    await release(handle);
    expect(await reading, {'version': 1});
  });

  test('paired.json held at startup keeps shares and notes intact, grants '
      'nothing, and the next start recovers everything', () async {
    final (a, b, shares, notes) = await seeded();
    await b.stop();
    final before = [
      b.pairedFile.readAsBytesSync(),
      shares.readAsBytesSync(),
      notes.readAsBytesSync(),
    ];
    final handle = await hold(b.pairedFile);
    await b.restart();
    expect(b.state.peers, isEmpty);
    await release(handle);
    await b.stop();
    expect(b.pairedFile.readAsBytesSync(), before[0]);
    expect(shares.readAsBytesSync(), before[1]);
    expect(notes.readAsBytesSync(), before[2]);
    expect(copiesOf(b, 'shares.json'), isEmpty);
    await b.restart();
    await meet(a, b);
    expect(b.state.peers[a.fingerprint]!.shares, hasLength(1));
    expect(b.entryOf(a.fingerprint)!.alias, 'Portátil');
  });

  test('shares.json and peers.json held at startup are neither set apart nor '
      'overwritten, and adding a folder answers not saved', () async {
    final (a, b, shares, notes) = await seeded();
    await b.stop();
    final before = [shares.readAsBytesSync(), notes.readAsBytesSync()];
    final handles = [await hold(shares), await hold(notes)];
    await b.restart();
    for (final handle in handles) {
      await release(handle);
    }
    expect(b.state.peers[a.fingerprint]!.shares, isEmpty);
    final other = '${b.base}\\other';
    Directory(other).createSync();
    b.picker.nextFolder = other;
    final added = await b.node.addShare(a.fingerprint);
    expect((added as ShareAdded).saved, isFalse);
    b.node.setAlias(a.fingerprint, 'Otro');
    await b.stop();
    expect(shares.readAsBytesSync(), before[0]);
    expect(notes.readAsBytesSync(), before[1]);
    expect(copiesOf(b, 'shares.json'), isEmpty);
  });

  test('unpairing one peer while shares.json was held forgets only its roots, '
      'even if it is paired again', () async {
    final (a, b, c) = await transferTrio(cAtB: PeerRelation.mine);
    for (final peer in [a, c]) {
      final folder = '${b.base}\\for-${peer.name}';
      Directory(folder).createSync();
      b.picker.nextFolder = folder;
      expect(await b.node.addShare(peer.fingerprint), isA<ShareAdded>());
    }
    await b.stop();
    final paired = b.pairedFile.readAsBytesSync();
    final shares = File('${b.dataPath}\\shares.json');
    final handle = await hold(shares);
    await b.restart();
    await release(handle);
    await b.node.unpair(a.fingerprint);
    await b.stop();
    expect(shares.existsSync(), isTrue);
    b.pairedFile.writeAsBytesSync(paired);
    await b.restart();
    expect(b.state.peers[a.fingerprint]!.shares, isEmpty);
    expect(b.state.peers[c.fingerprint]!.shares, hasLength(1));
  });

  test('roots revoked while shares.json was held all session do not come back '
      'when the peer is paired again', () async {
    final (a, b, shares, _) = await seeded();
    await b.stop();
    final paired = b.pairedFile.readAsStringSync();
    final handle = await hold(shares);
    await b.restart();
    await b.node.unpair(a.fingerprint);
    await Future<void>.delayed(const Duration(seconds: 3));
    await b.stop();
    await release(handle);
    b.pairedFile.writeAsStringSync(
      paired.replaceAll(
        RegExp('"pairedAt": "[^"]*"'),
        '"pairedAt": "${DateTime.now().toUtc().toIso8601String()}"',
      ),
    );
    await b.restart();
    expect(b.state.peers[a.fingerprint]!.shares, isEmpty);
    expect(copiesOf(b, 'shares.json'), [startsWith('shares.json.unpaired-')]);
    expect(
      b.state.notices.map((n) => n.kind),
      contains(NoticeKind.sharesPartlyReset),
    );
  });

  test('a network removed while networks.json was held is saved at close and '
      'keeps the other decisions', () async {
    final (_, b) = await transferNodes();
    await b.stop();
    final file = File('${b.dataPath}\\networks.json');
    final seed = NetworkTrustStore(JsonFileStore(file));
    await seed.load();
    await seed.setDecision('other', NetworkDecision.trusted, name: 'o');
    final handle = await hold(file);
    await b.restart();
    await b.node.stopUsingNetwork(homeNetwork);
    await release(handle);
    await b.stop();
    final after = NetworkTrustStore(JsonFileStore(file));
    await after.load();
    expect(after.decisionFor(homeNetwork), NetworkDecision.untrusted);
    expect(after.decisionFor('other'), NetworkDecision.trusted);
  });

  test('a rejected network held in networks.json is not written over the file '
      'until it can be read, then the rejection wins', () async {
    final dir = await Directory.systemTemp.createTemp('nexus_held_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}\\networks.json');
    final first = NetworkTrustStore(JsonFileStore(file));
    await first.setDecision('cafe', NetworkDecision.trusted, name: 'c');
    await first.setDecision('home', NetworkDecision.trusted, name: 'h');
    final before = file.readAsBytesSync();
    final store = NetworkTrustStore(JsonFileStore(file));
    var handle = await hold(file);
    await expectLater(store.load(), throwsA(isA<FileSystemException>()));
    expect(
      await store.setDecision('cafe', NetworkDecision.untrusted, name: 'c'),
      isFalse,
    );
    expect(store.hasUnsavedChanges, isTrue);
    await release(handle);
    expect(file.readAsBytesSync(), before);
    expect(await store.retrySave(), isTrue);
    final after = NetworkTrustStore(JsonFileStore(file));
    await after.load();
    expect(after.decisionFor('cafe'), NetworkDecision.untrusted);
    expect(after.decisionFor('home'), NetworkDecision.trusted);
  });

  test('a device ignored while ignored.json was held does not lose the '
      'previous ones', () async {
    final dir = await Directory.systemTemp.createTemp('nexus_held_');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}\\ignored.json');
    IgnoredDevicesStore open() =>
        IgnoredDevicesStore(JsonFileStore(file), isPaired: (_) => false);
    await open().ignore('A' * 64, name: 'old');
    final before = file.readAsBytesSync();
    final store = open();
    final handle = await hold(file);
    await expectLater(store.load(), throwsA(isA<FileSystemException>()));
    expect(await store.ignore('B' * 64, name: 'new'), IgnoreResult.notSaved);
    await release(handle);
    expect(file.readAsBytesSync(), before);
    expect(await store.retrySave(), isTrue);
    final after = open();
    await after.load();
    expect(after.devices.map((d) => d.name), unorderedEquals(['old', 'new']));
  });

  test('a held paired.json refuses to save a new list', () async {
    final (_, b) = await transferNodes();
    await b.stop();
    final before = b.pairedFile.readAsBytesSync();
    final store = PairedDevicesStore(
      JsonFileStore(b.pairedFile),
      ownerFingerprint: b.fingerprint,
    );
    final handle = await hold(b.pairedFile);
    await expectLater(store.load(), throwsA(isA<FileSystemException>()));
    await release(handle);
    expect(await store.retrySave(), isFalse);
    expect(b.pairedFile.readAsBytesSync(), before);
  });
}
