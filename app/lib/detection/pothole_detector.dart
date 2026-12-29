// Automatic pothole detection from phone accelerometer + gyroscope (pure Dart,
// no Flutter or plugin imports, so it runs in plain unit tests).
//
// Pipeline, one sample at a time (feed it at [DetectorConfig.sampleRateHz]):
//  1. Gravity estimate = slow low-pass of the raw accelerometer vector; the
//     vertical signal is the projection on it minus |g|. Works for any phone
//     orientation (mount or pocket).
//  2. Band-pass (high-pass + low-pass biquads) removes gravity drift and
//     engine vibration.
//  3. Trigger: |vertical| above a speed-scaled threshold (bigger jolts are
//     normal at higher speed).
//  4. After a short look-ahead, the event window is checked: it must stand out
//     from the road roughness before AND after it (rejects rough patches),
//     the gyro must be quiet (rejects the rider handling the phone), and its
//     shape decides pothole vs speed breaker: a breaker is smooth, mirror-
//     symmetric in time, starts upward, lifts the body, and usually comes after
//     braking; a pothole is a sharp jolt that drops first.
//
// Tuned only on synthetic rides (test/detection/ride_simulator.dart). Real
// thresholds need recorded rides: see docs/pothole-detector.md.
import 'dart:math' as math;

/// One sensor reading. Accelerometer includes gravity (m/s²), gyro in rad/s,
/// in the phone frame. [speed], [lat], [lng] are the latest GPS fix (null
/// before the first fix).
class SensorSample {
  final double t; // seconds
  final double ax, ay, az, gx, gy, gz;
  final double? speed, lat, lng;
  const SensorSample(this.t, this.ax, this.ay, this.az, this.gx, this.gy, this.gz,
      {this.speed, this.lat, this.lng});
}

enum BumpKind { pothole, speedBreaker }

/// A confirmed bump. The shape features are kept so recorded rides can be
/// labelled and the thresholds re-tuned on real data.
class Detection {
  final double t, peak, speed;
  final double? lat, lng;
  final BumpKind kind;
  final double symmetry, sharpness, lift; // lift: +1 body only rises, -1 only dips
  final bool firstUp, braked;
  const Detection({required this.t, required this.peak, required this.speed, required this.kind,
      required this.symmetry, required this.sharpness, required this.lift,
      required this.firstUp, required this.braked, this.lat, this.lng});
  @override
  String toString() => 'Detection(${kind.name} t=${t.toStringAsFixed(2)} peak=${peak.toStringAsFixed(1)} '
      'v=${speed.toStringAsFixed(1)} sym=${symmetry.toStringAsFixed(2)} sharp=${sharpness.toStringAsFixed(2)} '
      'lift=${lift.toStringAsFixed(2)} firstUp=$firstUp braked=$braked)';
}

class DetectorConfig {
  final double sampleRateHz;
  final double gravityTau; // s
  final double highPassHz, lowPassHz;
  final double minSpeed; // m/s; below this (stopped, walking, jams) nothing is detected
  final double baseThreshold, thresholdPerMps; // m/s², m/s² per m/s
  final double minContrast; // peak / background noise level
  final double maxGyro; // rad/s; above this the phone is being handled
  final double refractoryM; // metres; one event per wheelbase-ish distance
  final double sharpBreaker; // peak / peak of 0.2 s moving average; below = smooth
  final int breakerMinScore; // shape votes (of 6) needed to call a speed breaker
  const DetectorConfig({
    this.sampleRateHz = 100,
    this.gravityTau = 1.5,
    this.highPassHz = 0.3,
    this.lowPassHz = 20,
    this.minSpeed = 1.5,
    this.baseThreshold = 2.2,
    this.thresholdPerMps = 0.15,
    this.minContrast = 4,
    this.maxGyro = 2.5,
    this.refractoryM = 10,
    this.sharpBreaker = 1.8,
    this.breakerMinScore = 3,
  });
}

/// Direct-form biquad (RBJ cookbook), Butterworth Q.
class _Biquad {
  final double b0, b1, b2, a1, a2;
  double _x1 = 0, _x2 = 0, _y1 = 0, _y2 = 0;
  _Biquad._(this.b0, this.b1, this.b2, this.a1, this.a2);
  factory _Biquad(double fc, double fs, {required bool highPass}) {
    final w = 2 * math.pi * fc / fs, c = math.cos(w), al = math.sin(w) / (2 * math.sqrt1_2);
    final a0 = 1 + al;
    final b0 = (highPass ? (1 + c) : (1 - c)) / 2;
    final b1 = highPass ? -(1 + c) : (1 - c);
    return _Biquad._(b0 / a0, b1 / a0, b0 / a0, -2 * c / a0, (1 - al) / a0);
  }
  double call(double x) {
    final y = b0 * x + b1 * _x1 + b2 * _x2 - a1 * _y1 - a2 * _y2;
    _x2 = _x1; _x1 = x; _y2 = _y1; _y1 = y;
    return y;
  }
}

class PotholeDetector {
  final DetectorConfig cfg;
  final _Biquad _hp, _lp;
  final double _alpha;
  double? _gx, _gy, _gz;
  // History, newest last. Trimmed to [_keep] samples.
  final _vert = <double>[], _gyro = <double>[];
  final _samples = <SensorSample>[];
  final int _keep, _bgN, _look;
  int _total = 0; // samples seen; index of _vert[0] is _total - _vert.length
  // Triggers waiting for look-ahead: (absolute sample index, distance travelled).
  final _pending = <(int, double)>[];
  double _distance = 0, _lastEventAt = -1e9, _lastT = 0;
  final detections = <Detection>[];

  PotholeDetector([this.cfg = const DetectorConfig()])
      : _hp = _Biquad(cfg.highPassHz, cfg.sampleRateHz, highPass: true),
        _lp = _Biquad(cfg.lowPassHz, cfg.sampleRateHz, highPass: false),
        _alpha = 1 / (cfg.gravityTau * cfg.sampleRateHz),
        _keep = (8 * cfg.sampleRateHz).round(),
        _bgN = (1.5 * cfg.sampleRateHz).round(),
        _look = (2.5 * cfg.sampleRateHz).round();

  /// Feed one sample; returns the detection it completed, if any.
  Detection? add(SensorSample s) {
    final speed = s.speed ?? 0;
    if (_total > 0) _distance += speed * (s.t - _lastT);
    _lastT = s.t;
    if (_gx == null) { _gx = s.ax; _gy = s.ay; _gz = s.az; }
    _gx = _gx! + _alpha * (s.ax - _gx!);
    _gy = _gy! + _alpha * (s.ay - _gy!);
    _gz = _gz! + _alpha * (s.az - _gz!);
    final gn = math.sqrt(_gx! * _gx! + _gy! * _gy! + _gz! * _gz!);
    final v = (s.ax * _gx! + s.ay * _gy! + s.az * _gz!) / gn - gn;
    _vert.add(_lp(_hp(v)));
    _gyro.add(math.sqrt(s.gx * s.gx + s.gy * s.gy + s.gz * s.gz));
    _samples.add(s);
    _total++;
    if (_vert.length > 2 * _keep) { // trim in batches: amortised O(1) per sample
      _vert.removeRange(0, _keep); _gyro.removeRange(0, _keep); _samples.removeRange(0, _keep);
    }

    final warm = _total > 3 * cfg.sampleRateHz; // filters and gravity settle
    final threshold = cfg.baseThreshold + cfg.thresholdPerMps * speed;
    // Triggers at least 0.3 s apart (the peak search covers that span), so a
    // noise trigger cannot hide a pothole right after it.
    if (warm && speed >= cfg.minSpeed && _vert.last.abs() > threshold &&
        (_pending.isEmpty || _total - 1 - _pending.last.$1 >= 0.3 * cfg.sampleRateHz)) {
      _pending.add((_total - 1, _distance));
    }
    if (_pending.isNotEmpty && _total - 1 - _pending.first.$1 >= _look) {
      final (trig, dist) = _pending.removeAt(0);
      if (dist - _lastEventAt < cfg.refractoryM) return null;
      final d = _evaluate(trig);
      if (d != null) {
        _lastEventAt = dist; // refractory also after a breaker (rear axle)
        detections.add(d);
        return d;
      }
    }
    return null;
  }

  double _at(List<double> l, int abs) => l[abs - (_total - l.length)];

  /// Robust noise level of [from, to) (absolute indices): median |x| scaled
  /// to a Gaussian sigma, so one rear-axle hit in the window does not count.
  double _noise(int from, int to) {
    final first = _total - _vert.length;
    from = math.max(from, first); to = math.min(to, _total);
    if (to <= from) return 0;
    final a = [for (var i = from; i < to; i++) _at(_vert, i).abs()]..sort();
    return 1.4826 * a[a.length ~/ 2];
  }

  Detection? _evaluate(int trig) {
    final fs = cfg.sampleRateHz;
    // Peak = largest |vertical| in the 0.3 s after the trigger.
    var peakI = trig;
    for (var i = trig; i < trig + (0.3 * fs).round(); i++) {
      if (_at(_vert, i).abs() > _at(_vert, peakI).abs()) peakI = i;
    }
    final peakS = _samples[peakI - (_total - _samples.length)];
    final gpsSpeed = peakS.speed ?? 0;
    final peak = _at(_vert, peakI).abs();
    // Event span: a 2.5 m stretch of road, clamped to what the look-ahead holds.
    final half = (fs * (2.5 / math.max(gpsSpeed, cfg.minSpeed)).clamp(0.25, 0.9) / 2).round();

    // Energy centre of the event, then a window centred on it.
    var e = 0.0, ei = 0.0;
    for (var i = peakI - half; i <= peakI + half; i++) { final x = _at(_vert, i); e += x * x; ei += i * x * x; }
    final c = (ei / e).round();
    final from = c - half, to = c + half + 1;
    final w = [for (var i = from; i < to; i++) _at(_vert, i)];

    // Background: 1.5 s on each side of the event. Rough patches are not isolated.
    final bg = math.max(_noise(from - _bgN, from), _noise(to, to + _bgN));
    if (peak < cfg.minContrast * bg) return null;

    // Phone handled (picked up, pocket shuffle): gyro spike around the event.
    for (var i = math.max(from - (0.5 * fs).round(), _total - _gyro.length); i < to + (0.5 * fs).round(); i++) {
      if (_at(_gyro, i) > cfg.maxGyro) return null;
    }

    // Shape. Symmetry: correlation of the window with its time-mirror.
    var num = 0.0, den = 0.0;
    for (var k = 0; k <= half; k++) {
      final a = w[half + k], b = w[half - k];
      num += a * b; den += (a * a + b * b) / 2;
    }
    final symmetry = num / den;
    // First lobe above 40% of the peak: up (+) for a ramp, down (-) for a drop.
    final firstUp = w.firstWhere((x) => x.abs() > 0.4 * peak, orElse: () => 0) > 0;
    // Smoothness: a 0.2 s moving average keeps most of a breaker's peak but
    // flattens a pothole's impact spike.
    final m = math.max(1, (0.2 * fs).round());
    var run = 0.0, smooth = 0.0;
    for (var i = 0; i < w.length; i++) {
      run += w[i] - (i >= m ? w[i - m] : 0);
      if (i >= m - 1) smooth = math.max(smooth, (run / m).abs());
    }
    final sharpness = peak / smooth;
    // Body displacement (double integral, de-meaned velocity): does it rise or dip?
    final vel = <double>[];
    var acc = 0.0;
    for (final a in w) { acc += a / fs; vel.add(acc); }
    final vMean = vel.reduce((a, b) => a + b) / vel.length;
    var dsp = 0.0, up = 0.0, down = 0.0;
    for (final x in vel) { dsp += (x - vMean) / fs; up = math.max(up, dsp); down = math.min(down, dsp); }
    // Braking: GPS speed 3 s before the event 30% higher (Dhaka drivers slow for breakers).
    final bi = from - (3 * fs).round() - (_total - _samples.length);
    final braked = bi >= 0 && (_samples[bi].speed ?? 0) > 1.3 * gpsSpeed;

    final lift = up - down == 0 ? 0.0 : (up + down) / (up - down);

    final votes = (sharpness < cfg.sharpBreaker ? 2 : 0) + (symmetry > 0.7 ? 1 : 0) +
        (firstUp ? 1 : 0) + (lift > 0 ? 1 : 0) + (braked ? 1 : 0);
    return Detection(t: peakS.t, peak: peak, speed: gpsSpeed,
        kind: votes >= cfg.breakerMinScore ? BumpKind.speedBreaker : BumpKind.pothole,
        symmetry: symmetry, sharpness: sharpness, lift: lift, firstUp: firstUp, braked: braked,
        lat: peakS.lat, lng: peakS.lng);
  }
}
