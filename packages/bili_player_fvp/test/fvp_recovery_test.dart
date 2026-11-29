import 'package:bili_player_fvp/src/fvp_recovery.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('stall recovery policy', () {
    test('progress keeps the watchdog quiet', () {
      final policy = FvpStallRecoveryPolicy(
        stallAfter: const Duration(seconds: 6),
        cooldown: const Duration(seconds: 30),
      );
      var now = Duration.zero;
      for (var second = 0; second <= 20; second++) {
        now = Duration(seconds: second);
        expect(
          policy.sample(
            position: Duration(milliseconds: second * 1000),
            now: now,
          ),
          isFalse,
        );
      }
    });

    test('a frozen position recovers once per cooldown', () {
      final policy = FvpStallRecoveryPolicy(
        stallAfter: const Duration(seconds: 6),
        cooldown: const Duration(seconds: 30),
      );
      const frozen = Duration(seconds: 10);
      expect(policy.sample(position: frozen, now: Duration.zero), isFalse);
      expect(
        policy.sample(position: frozen, now: const Duration(seconds: 5)),
        isFalse,
      );
      expect(
        policy.sample(position: frozen, now: const Duration(seconds: 6)),
        isTrue,
      );
      // Still frozen, but the cooldown has not elapsed.
      expect(
        policy.sample(position: frozen, now: const Duration(seconds: 20)),
        isFalse,
      );
      expect(
        policy.sample(position: frozen, now: const Duration(seconds: 36)),
        isTrue,
      );
    });

    test('a backward seek is progress rather than a stall', () {
      final policy = FvpStallRecoveryPolicy(
        stallAfter: const Duration(seconds: 2),
      );
      expect(
        policy.sample(
          position: const Duration(seconds: 60),
          now: Duration.zero,
        ),
        isFalse,
      );
      expect(
        policy.sample(
          position: const Duration(seconds: 5),
          now: const Duration(seconds: 10),
        ),
        isFalse,
      );
      expect(
        policy.sample(
          position: const Duration(seconds: 5),
          now: const Duration(seconds: 11),
        ),
        isFalse,
      );
      expect(
        policy.sample(
          position: const Duration(seconds: 5),
          now: const Duration(seconds: 13),
        ),
        isTrue,
      );
    });

    test('suspend forgets a stall but keeps the recovery cooldown', () {
      final policy = FvpStallRecoveryPolicy(
        stallAfter: const Duration(seconds: 2),
        cooldown: const Duration(seconds: 30),
      );
      const frozen = Duration(seconds: 7);
      expect(policy.sample(position: frozen, now: Duration.zero), isFalse);
      expect(
        policy.sample(position: frozen, now: const Duration(seconds: 3)),
        isTrue,
      );
      policy.suspend();
      expect(
        policy.sample(position: frozen, now: const Duration(seconds: 4)),
        isFalse,
      );
      expect(
        policy.sample(position: frozen, now: const Duration(seconds: 7)),
        isFalse,
      );
      expect(
        policy.sample(position: frozen, now: const Duration(seconds: 40)),
        isTrue,
      );
    });
  });

  group('source failover', () {
    test('consumes mirrors once and reports exhaustion', () {
      final failover = FvpSourceFailover([
        Uri.parse('https://a.example/video'),
        Uri.parse('https://b.example/video'),
        Uri.parse('https://a.example/video'),
      ]);
      expect(failover.remaining, 2);
      expect(failover.next(), Uri.parse('https://a.example/video'));
      expect(failover.next(), Uri.parse('https://b.example/video'));
      expect(failover.hasNext, isFalse);
      expect(failover.next(), isNull);
    });

    test('an empty mirror list never rotates', () {
      final failover = FvpSourceFailover(const []);
      expect(failover.hasNext, isFalse);
      expect(failover.next(), isNull);
    });
  });
}
