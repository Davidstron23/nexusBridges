import 'package:nexus_bridges_core/src/outbox/pace.dart';
import 'package:nexus_bridges_core/src/pairing/pairing.dart';
import 'package:nexus_bridges_core/src/protocol/protocol.dart';
import 'package:nexus_bridges_core/src/server/rate_limiter.dart';
import 'package:nexus_bridges_core/src/transfer/rate_limits.dart';
import 'package:test/test.dart';

const String peer = 'aaaa';
const Duration minute = Duration(minutes: 1);

final class Simulation {
  Duration now = const Duration(hours: 5);
  Duration longestWait = Duration.zero;
  int refused = 0;
  late final SendPace pace = SendPace(clock: () => now);
  late final TransferRateLimiter byPeer = TransferRateLimiter(clock: () => now);
  late final RateLimiter byAddress = RateLimiter(
    maxPerWindow: Limits.mineTransferRequestsPerMinute,
    window: minute,
    block: Limits.routeBlock,
    now: () => DateTime.utc(2026).add(now),
  );

  Duration send(int count, {required Duration each}) {
    final start = now;
    for (var left = count; left > 0; left--) {
      for (;;) {
        final wait = pace.waitBefore(peer, left);
        if (wait == Duration.zero) break;
        if (wait > longestWait) longestWait = wait;
        now += wait;
      }
      now += each ~/ 2;
      final verdict = byPeer.check(
        peer,
        TransferRoute.offer,
        PeerRelation.mine,
      );
      if (verdict != RateVerdict.allowed || !byAddress.allow(peer)) refused++;
      now += each ~/ 2;
      pace.note(peer);
    }
    return now - start;
  }
}

void main() {
  test('the budget stays under the limit of the receiver', () {
    expect(Limits.queueBurst, lessThan(Limits.queueSendsPerMinute));
    expect(
      Limits.queueSendsPerMinute,
      lessThan(Limits.mineTransferRequestsPerMinute),
    );
  });

  test('up to the budget there is no wait at all', () {
    final s = Simulation();
    s.send(Limits.queueSendsPerMinute, each: const Duration(milliseconds: 40));
    expect(s.longestWait, Duration.zero);
    expect(s.refused, 0);
  });

  for (final count in [301, 400, 1000]) {
    for (final each in [0, 4, 40, 200, 1000]) {
      test('$count files of $each ms are never refused', () {
        final s = Simulation();
        s.send(count, each: Duration(milliseconds: each));
        expect(s.refused, 0);
      });
    }
  }

  test('400 files keep moving and beat the fixed 200 ms gap', () {
    const each = Duration(milliseconds: 40);
    final s = Simulation();
    final total = s.send(400, each: each);
    expect(total, lessThan((each + const Duration(milliseconds: 200)) * 400));
    expect(s.longestWait, lessThan(const Duration(seconds: 1)));
  });

  test('several selections in a row share the budget', () {
    final s = Simulation();
    for (var i = 0; i < 10; i++) {
      s.send(100, each: const Duration(milliseconds: 40));
    }
    expect(s.refused, 0);
  });

  test('a peer has its own budget and gets it back after the window', () {
    final s = Simulation();
    s.send(Limits.queueSendsPerMinute, each: Duration.zero);
    expect(s.pace.waitBefore(peer, 1), minute);
    expect(s.pace.waitBefore('bbbb', 1), Duration.zero);
    s.now += minute;
    expect(s.pace.waitBefore(peer, 1), Duration.zero);
  });
}
