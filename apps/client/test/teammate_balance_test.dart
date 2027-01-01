import 'package:flutter_test/flutter_test.dart';
import 'package:tuomeng/core/profile_store.dart';
import 'package:tuomeng/core/teammate_balance.dart';

/// Match the post-gain peak the receiver returns, including clipping.
class _Voice {
  final balance = TeammateBalance();
  int now = 0;
  int writes = 0;
  double manual = 1;
  double get applied => (balance.gain * manual).clamp(0.0, 2.0);

  void play(double? input, {int ticks = 1, bool speaking = true}) {
    for (var i = 0; i < ticks; i++) {
      final change = balance.observe(
        nowMs: now,
        level: input == null ? null : (input * applied).clamp(0.0, 1.0),
        appliedVolume: applied,
        speaking: speaking,
      );
      if (change) {
        writes++;
        balance.applied(now);
      }
      now += 50;
    }
  }
}

void main() {
  test('old profiles default to balanced listening and keep manual levels', () {
    UserProfileSettings load(Map<String, dynamic> json) =>
        UserProfileSettings.fromJson(json, fallbackClientId: 'client');
    final old = load({
      'listeningLevels': {'p': .66, 'q': 0},
    });
    expect(old.autoBalanceTeammates, isTrue);
    final saved = load(old.copyWith(autoBalanceTeammates: false).toJson());
    expect(saved.copyWith(nickname: 'new').autoBalanceTeammates, isFalse);
    expect(saved.listeningLevels, old.listeningLevels);
    expect(saved.audioProcessing.autoGainControl, isTrue);
  });

  test('two talkers converge independently through repeated third joins', () {
    final loud = _Voice();
    final quiet = _Voice();
    for (var i = 0; i < 12; ++i) {
      final visitor = _Voice();
      expect(visitor.applied, 1);
      for (var j = 0; j < 30; ++j) {
        loud.play(.5);
        quiet.play(.045);
        visitor.play(i.isEven ? .9 : .001);
      }
      expect(visitor.applied, i.isEven ? lessThan(.4) : equals(1));
    }
    expect(quiet.applied, inInclusiveRange(1.5, 1.65));
    expect(loud.applied, inInclusiveRange(.2, .35));
    expect(.5 * loud.applied / (.045 * quiet.applied), lessThan(2.2));
    // No continuous native writes once the signal has settled.
    expect(loud.writes, lessThan(8));
    expect(quiet.writes, lessThan(8));
  });

  test('measured output gain cannot cancel a personal volume preference', () {
    for (final manual in [.5, 1.0, 2.0]) {
      final talker = _Voice()..manual = manual;
      talker.play(.24, ticks: 60);
      expect(talker.applied / manual, closeTo(.5, .045));
      final stable = talker.applied;
      talker.play(.24, ticks: 300);
      expect(talker.applied, stable);
    }
  });

  test('speech evidence required, pauses drop boosts and lost data resets', () {
    final talker = _Voice();
    talker.play(.004, ticks: 60);
    talker.play(.044, ticks: 60, speaking: false);
    talker.play(.044, ticks: 5);
    expect(talker.writes, 0);
    talker.play(.044, ticks: 50);
    expect(talker.applied, greaterThan(1.4));
    talker.play(.02, ticks: 10, speaking: false);
    expect(talker.applied, 1);
    talker.play(.044, ticks: 50);
    expect(talker.applied, greaterThan(1.4));
    talker.play(.003, ticks: 10);
    expect(talker.applied, 1);
    talker.play(.99);
    expect(talker.applied, lessThan(.55));
    talker.play(null, ticks: 20);
    expect(talker.applied, 1);
    talker.manual = 0;
    talker.play(1, ticks: 40);
    expect(talker.applied, 0);
  });

  test('discard the previous peak window after changing the native gain', () {
    final talker = _Voice();
    talker.play(.45);
    final reduced = talker.applied;
    talker.play(1, ticks: 4);
    expect(talker.applied, reduced);
    talker.play(.45, ticks: 60);
    expect(talker.applied, inInclusiveRange(.28, .36));
  });
}
