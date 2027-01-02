import 'dart:async';

/// One set of clocks per voice connection. Once direct recovery takes over
/// the SDK, neither a periodic probe nor a late renewal can start another loop.
class CallReconnectCoordinator {
  (int, Future<void>)? _renewing;

  // Timer, HTTP state checks and media handshakes can all observe expiry
  // together. Every waiter needs the new grant before its one allowed retry.
  Future<void> refresh(int generation, Future<void> Function() renew) {
    final pending = _renewing;
    if (pending != null && pending.$1 == generation) return pending.$2;
    late final Future<void> job;
    job = Future<void>.sync(renew).whenComplete(() {
      if (identical(_renewing?.$2, job)) _renewing = null;
    });
    _renewing = (generation, job);
    return job;
  }

  // Brief network changes normally recover in place. Bound a stalled
  // transport without resetting the clock on repeated SDK notifications.
  static const sdkGrace = Duration(seconds: 6);
  Stopwatch? _interruption;
  int get interruptedMs => _interruption?.elapsedMilliseconds ?? 0;
  Timer? _sdk, _deadline, _retry, _probe, _renewal, _poll;
  bool _recovering = false;
  bool get recovering => _recovering;
  bool get watchingSdk => _sdk != null;
  bool get probing => _probe?.isActive ?? false;
  bool get polling => _poll != null;
  bool get hasDeadline => _deadline != null;
  bool get hasTimers => [
    _sdk,
    _deadline,
    _retry,
    _probe,
    _renewal,
    _poll,
  ].any((t) => t?.isActive == true);

  void watchSdk(void Function() timeout) {
    if (_recovering || watchingSdk) return;
    _interruption = Stopwatch()..start();
    _sdk = Timer(sdkGrace, () {
      _sdk = null;
      timeout();
    });
  }

  void endSdkWatch() {
    _interruption = null;
    _sdk?.cancel();
    _sdk = null;
  }

  void cancelProbe() {
    _probe?.cancel();
    _probe = null;
  }

  void recheck(void Function() task) {
    cancelProbe();
    if (!_recovering) _probe = Timer(const Duration(seconds: 1), task);
  }

  void cancelRenewal() {
    _renewal?.cancel();
    _renewal = null;
  }

  void renewAfter(Duration delay, void Function() run) {
    cancelRenewal();
    if (!_recovering) _renewal = Timer(delay, run);
  }

  void renew(DateTime expiry, void Function() run) {
    final remaining = expiry.difference(DateTime.now().toUtc());
    renewAfter(
      remaining > const Duration(minutes: 2)
          ? remaining - const Duration(minutes: 2)
          : const Duration(seconds: 30),
      run,
    );
  }

  void poll(bool streaming, void Function() task) {
    _poll?.cancel();
    if (!_recovering) {
      _poll = Timer.periodic(
        Duration(seconds: streaming ? 60 : 8),
        (_) => task(),
      );
    }
  }

  void begin(void Function() expired) {
    if (_recovering) return;
    reset();
    _recovering = true;
    _deadline = Timer(const Duration(minutes: 5), () {
      _deadline = null;
      _retry?.cancel();
      _retry = null;
      expired();
    });
  }

  static Duration backoff(int attempt) => Duration(
    seconds: switch (attempt) {
      1 => 1,
      2 => 3,
      3 => 6,
      _ => 10,
    },
  );
  void retry(Duration delay, void Function() run) {
    _retry?.cancel();
    if (!_recovering || _deadline == null) return;
    _retry = Timer(delay, () {
      _retry = null;
      run();
    });
  }

  void reset() {
    _recovering = false;
    endSdkWatch();
    cancelProbe();
    cancelRenewal();
    _deadline?.cancel();
    _deadline = null;
    _retry?.cancel();
    _retry = null;
    _poll?.cancel();
    _poll = null;
  }
}
