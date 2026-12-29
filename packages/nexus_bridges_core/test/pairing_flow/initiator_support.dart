import 'dart:async';

import 'package:nexus_bridges_core/src/identity/identity.dart';
import 'package:nexus_bridges_core/src/pairing_flow/pairing_flow.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:test/test.dart';

import '../server/api_server_harness.dart';
import 'initiator_harness.dart';

late DeviceIdentity ia;
late DeviceIdentity ib;
late DeviceIdentity ic;
late DeviceIdentity ix;

void prepareInitiatorIdentities() {
  ia = DeviceIdentity.generate();
  ib = DeviceIdentity.generate();
  ic = DeviceIdentity.generate();
  ix = DeviceIdentity.generate();
}

Future<PairingStack> stackA({
  StackClock? clock,
  Duration pollHold = const Duration(milliseconds: 200),
  Duration saveTimeout = Limits.pairingMessageTimeout,
}) => PairingStack.start(
  identity: ia,
  address: loopback,
  name: 'Stack A',
  clock: clock,
  pollHold: pollHold,
  saveTimeout: saveTimeout,
);

Future<PairingStack> stackB({
  StackClock? clock,
  Duration pollHold = const Duration(milliseconds: 200),
  Duration saveTimeout = Limits.pairingMessageTimeout,
}) => PairingStack.start(
  identity: ib,
  address: otherLoopback,
  name: 'Stack B',
  clock: clock,
  pollHold: pollHold,
  saveTimeout: saveTimeout,
);

Future<PairingStack> stackC() =>
    PairingStack.start(identity: ic, address: stackLoopbackC, name: 'Stack C');

Future<(PairingStack, PairingStack)> twoStacks({
  StackClock? clockA,
  StackClock? clockB,
  Duration pollHoldB = const Duration(milliseconds: 200),
  Duration saveTimeoutB = Limits.pairingMessageTimeout,
}) async {
  final a = await stackA(clock: clockA);
  final b = await stackB(
    clock: clockB,
    pollHold: pollHoldB,
    saveTimeout: saveTimeoutB,
  );
  return (a, b);
}

Future<void> bothComparing(PairingStack a, PairingStack b) => waitUntil(
  () =>
      a.view?.phase == PairingPhase.comparing &&
      b.view?.phase == PairingPhase.comparing,
  reason: 'both comparing',
);

Future<void> begin(PairingStack a, PairingStack b) async {
  expect(a.coordinator.tryPair(a.targetOf(b)), PairStart.started);
  await bothComparing(a, b);
}

Future<void> outcomeOf(PairingStack stack, PairingOutcome outcome) => waitUntil(
  () => stack.view?.outcome == outcome,
  reason: '${stack.name} $outcome (now ${stack.view?.outcome})',
);

Future<FakeReceiver> fakeB() => FakeReceiver.of(ib);

PairingTarget fakeTarget(PairingStack a, FakeReceiver fake) =>
    a.targetAt(fake.address, fake.port, fingerprint: fake.fingerprint);

Future<void> fakeComparing(PairingStack a, FakeReceiver fake) async {
  expect(a.coordinator.tryPair(fakeTarget(a, fake)), PairStart.started);
  await waitUntil(
    () => a.view?.phase == PairingPhase.comparing,
    reason: 'initiator comparing',
  );
}
