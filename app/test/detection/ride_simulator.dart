// Synthetic Dhaka rides with labelled road features, for tuning and scoring
// the pothole detector. Not a test file itself (no _test suffix).
//
// Physics, kept small on purpose:
//  - Road height = mild background roughness + features (pothole, speed
//    breaker, rough patch). A wheel of radius R only drops R - sqrt(R² - (L/2)²)
//    into a pothole of length L (tyre bridging).
//  - Each axle is a quarter-car (body + wheel, tyre that can leave the road);
//    the phone feels the mean body acceleration of both axles.
//  - Speed: per-vehicle cruise with segment changes, traffic stops, braking
//    before most speed breakers.
//  - Phone: random orientation (mount: upright in a holder; pocket: anything,
//    swaying, plus a thigh/seat low-pass), engine vibration, sensor noise,
//    rider handling the phone (big gyro + accel bursts), GPS at 1 Hz with
//    noisy speed and ~4 m position error.
import 'dart:math' as math;

import 'package:potholealert_app/detection/pothole_detector.dart';

enum Vehicle { rickshaw, cng, bus }

enum Placement { mount, pocket }

enum FeatureKind { pothole, speedBreaker, roughPatch, handling }

class VehicleSpec {
  final double cruise, wheelbase, wheelRadius, bodyHz, damping, wheelHz, engineHz, engineAmp, accel;
  const VehicleSpec(this.cruise, this.wheelbase, this.wheelRadius, this.bodyHz, this.damping,
      this.wheelHz, this.engineHz, this.engineAmp, this.accel);
}

// Cycle rickshaw: no engine, stiff (seat cushion + passengers damp it), bicycle wheels.
// CNG auto-rickshaw: small wheels, stiff, loud engine. Bus: soft, long.
const specs = {
  Vehicle.rickshaw: VehicleSpec(3.5, 1.4, 0.33, 3.5, 0.35, 12, 0, 0, 0.6),
  Vehicle.cng: VehicleSpec(7, 1.95, 0.2, 2.5, 0.2, 11, 28, 1.5, 1.2),
  Vehicle.bus: VehicleSpec(8, 5.5, 0.5, 1.3, 0.3, 10, 22, 0.6, 0.8),
};

class RoadFeature {
  final FeatureKind kind;
  final double x, length, size; // size: depth / height / roughness RMS (m)
  final double slowTo; // speed breakers: target speed (0 = driver does not slow)
  double? hitTime; // when the front wheel reached x
  RoadFeature(this.kind, this.x, this.length, this.size, {this.slowTo = 0});
}

class Ride {
  final Vehicle vehicle;
  final Placement placement;
  final List<SensorSample> samples;
  final List<double> position; // front-axle distance travelled, per sample
  final List<RoadFeature> features;
  Ride(this.vehicle, this.placement, this.samples, this.position, this.features);
}

const _g = 9.81, _fs = 100.0, _sub = 10;

Ride simulateRide(int seed, Vehicle vehicle, Placement placement, {double lengthM = 1500}) {
  final rnd = math.Random(seed);
  double u(double a, double b) => a + (b - a) * rnd.nextDouble();
  double gauss() => math.sqrt(-2 * math.log(1 - rnd.nextDouble())) * math.cos(2 * math.pi * rnd.nextDouble());
  final spec = specs[vehicle]!;

  // --- Road layout.
  final features = <RoadFeature>[];
  final stops = <double, double>{}; // position -> seconds stopped
  for (var x = 40.0; x < lengthM - 60; x += u(30, 90)) {
    final r = rnd.nextDouble();
    if (r < 0.4) {
      features.add(RoadFeature(FeatureKind.pothole, x, u(0.4, 1.5), u(0.03, 0.12)));
    } else if (r < 0.65) {
      final slow = rnd.nextDouble() < 0.8;
      features.add(RoadFeature(FeatureKind.speedBreaker, x, u(1.0, 3.0), u(0.06, 0.12),
          slowTo: slow ? u(1.5, vehicle == Vehicle.bus ? 4 : 3) : 0));
    } else if (r < 0.85) {
      features.add(RoadFeature(FeatureKind.roughPatch, x, u(10, 40), u(0.003, 0.008)));
      x += features.last.length;
    } else if (r < 0.93) {
      features.add(RoadFeature(FeatureKind.handling, x, u(0.6, 1.2), u(1.0, 2.0)));
    } else {
      stops[x] = u(5, 40); // traffic jam / signal
    }
  }

  // Sum-of-sines roughness; each patch gets its own components.
  // Amplitude grows with wavelength (road PSD ~ n^-2), normalised to [rms].
  List<List<double>> sines(int n, double rms, double minWl, double maxWl) {
    final wls = List.generate(n, (_) => math.exp(u(math.log(minWl), math.log(maxWl))));
    final norm = math.sqrt(wls.fold(0.0, (a, w) => a + w * w / 2));
    return [for (final wl in wls) [2 * math.pi / wl, u(0, 2 * math.pi), rms * wl / norm]];
  }
  final base = sines(8, u(0.002, 0.004), 0.5, 10);
  final patches = {for (final f in features.where((f) => f.kind == FeatureKind.roughPatch)) f: sines(8, f.size, 0.5, 4)};

  double road(double x, double r) {
    var h = 0.0;
    for (final s in base) { h += s[2] * math.sin(s[0] * x + s[1]); }
    for (final f in features) {
      final d = x - f.x;
      if (d < 0 || d > f.length) continue;
      switch (f.kind) {
        case FeatureKind.pothole:
          final drop = math.min(f.size, r - math.sqrt(math.max(0, r * r - f.length * f.length / 4)));
          const edge = 0.04; // broken edge, not a cliff
          h -= drop * math.min(1, math.min(d, f.length - d) / edge);
        case FeatureKind.speedBreaker:
          h += f.size / 2 * (1 - math.cos(2 * math.pi * d / f.length));
        case FeatureKind.roughPatch:
          final taper = math.min(1, math.min(d, f.length - d) / 2);
          for (final s in patches[f]!) { h += taper * s[2] * math.sin(s[0] * x + s[1]); }
        case FeatureKind.handling:
          break;
      }
    }
    return h;
  }

  // --- Phone pose. Euler roll/pitch/yaw, phone frame -> world (x fwd, y left, z up).
  final mount = placement == Placement.mount;
  final roll0 = mount ? u(-0.2, 0.2) : u(-math.pi, math.pi);
  final pitch0 = mount ? u(1.0, 1.45) : u(-math.pi / 2, math.pi / 2);
  final yaw0 = mount ? u(-0.3, 0.3) : u(-math.pi, math.pi);
  final swayPh = u(0, 2 * math.pi);

  // --- Vehicle state.
  final ks = math.pow(2 * math.pi * spec.bodyHz, 2).toDouble(), cs = 2 * spec.damping * 2 * math.pi * spec.bodyHz;
  const mu = 0.15;
  final kt = math.pow(2 * math.pi * spec.wheelHz, 2) * mu;
  final axle = [for (var i = 0; i < 2; i++) [0.0, 0.0, 0.0, 0.0]]; // xs, vs, xu, vu
  var thighY = 0.0, thighV = 0.0; // pocket: thigh on the seat
  const thighW = 2 * math.pi * 5, thighZ = 0.35;

  final heading = u(0, 2 * math.pi);
  final lat0 = u(23.72, 23.86), lng0 = u(90.36, 90.44);
  final samples = <SensorSample>[], position = <double>[];
  var x = 0.0, v = 0.0, t = 0.0, enginePh = 0.0, stopUntil = -1.0, segMul = 1.0, nextSeg = 0.0;
  double? gpsSpeed, gpsLat, gpsLng;
  var nextFix = 0.0, prevPitch = 0.0, prevRoll = 0.0, prevYaw = 0.0;
  final stopList = stops.keys.toList()..sort();
  final dt = 1 / (_fs * _sub);

  while (x < lengthM) {
    // Target speed.
    if (x >= nextSeg) { segMul = u(0.6, 1.15); nextSeg = x + u(50, 200); }
    var cap = spec.cruise * segMul;
    for (final f in features) {
      if (f.kind != FeatureKind.speedBreaker || f.slowTo == 0) continue;
      final ahead = f.x - x;
      if (ahead > -(f.length + spec.wheelbase)) {
        cap = math.min(cap, ahead <= 0 ? f.slowTo : math.sqrt(f.slowTo * f.slowTo + 2 * 1.5 * ahead));
      }
    }
    if (t < stopUntil) {
      cap = 0;
    } else {
      for (final s in stopList) {
        final ahead = s - x;
        if (ahead > 0 && ahead < 40) cap = math.min(cap, math.sqrt(2 * 2.0 * ahead));
        if (ahead <= 0 && ahead > -0.5 && v < 0.3 && stopUntil < t - 1) { stopUntil = t + stops[s]!; stops[s] = 0; }
      }
      if (cap < 0.3) cap = 0.3; // creep to the stop line
    }
    final targetA = ((cap - v) * 2).clamp(-3.0, spec.accel);

    // Physics substeps.
    double aBody = 0;
    for (var k = 0; k < _sub; k++) {
      v = math.max(0, v + targetA * dt);
      x += v * dt;
      t += dt;
      aBody = 0;
      for (var i = 0; i < 2; i++) {
        final st = axle[i];
        final h = road(x - i * spec.wheelbase, spec.wheelRadius);
        final ft = math.max(kt * (h - st[2]), -(1 + mu) * _g); // tyre cannot pull the wheel down
        final fsus = ks * (st[2] - st[0]) + cs * (st[3] - st[1]);
        st[1] += fsus * dt; st[0] += st[1] * dt;
        st[3] += (ft - fsus) / mu * dt; st[2] += st[3] * dt;
        aBody += fsus / 2;
      }
      if (!mount) {
        final bodyX = (axle[0][0] + axle[1][0]) / 2, bodyV = (axle[0][1] + axle[1][1]) / 2;
        final a = thighW * thighW * (bodyX - thighY) + 2 * thighZ * thighW * (bodyV - thighV);
        thighV += a * dt; thighY += thighV * dt;
        aBody = a;
      }
      for (final f in features) {
        if (f.hitTime == null && x >= f.x) f.hitTime = t;
      }
    }

    // Phone orientation, incl. sway (pocket) and handling bursts.
    var roll = roll0, pitch = pitch0, yaw = yaw0;
    var handAcc = 0.0;
    if (!mount) {
      roll += 0.08 * math.sin(2 * math.pi * 0.3 * t + swayPh);
      pitch += 0.06 * math.sin(2 * math.pi * 0.21 * t + 2 * swayPh);
    }
    for (final f in features) {
      if (f.kind != FeatureKind.handling || f.hitTime == null) continue;
      final p = (t - f.hitTime!) / f.length;
      if (p < 0 || p > 1) continue;
      final w = (1 - math.cos(2 * math.pi * p)) / 2;
      roll += f.size * w;
      yaw += 0.5 * f.size * w;
      handAcc = 3 * w * math.sin(2 * math.pi * 3 * t);
    }
    final dRoll = (roll - prevRoll) * _fs, dPitch = (pitch - prevPitch) * _fs, dYaw = (yaw - prevYaw) * _fs;
    prevRoll = roll; prevPitch = pitch; prevYaw = yaw;
    final vehPitchRate = (axle[0][1] - axle[1][1]) / spec.wheelbase;

    // Specific force in the world frame.
    enginePh += 2 * math.pi * spec.engineHz * (0.8 + 0.4 * v / spec.cruise) / _fs;
    final eng = (v > 0.1 || vehicle != Vehicle.rickshaw ? spec.engineAmp : 0) * (mount ? 1 : 0.3) * math.sin(enginePh);
    final pedal = vehicle == Vehicle.rickshaw && v > 0.5 ? 0.3 * math.sin(2 * math.pi * 1.0 * t) : 0.0;
    final fw = [targetA + 0.3 * eng + 0.05 * gauss(), pedal + 0.1 * gauss(), _g + aBody + eng + pedal * 0.5];

    // Rotate world -> phone: f_phone = R^T f_world, R = Rz(yaw) Ry(pitch) Rx(roll).
    final cr = math.cos(roll), sr = math.sin(roll), cp = math.cos(pitch), sp = math.sin(pitch);
    final cy = math.cos(yaw), sy = math.sin(yaw);
    final r = [
      [cy * cp, cy * sp * sr - sy * cr, cy * sp * cr + sy * sr],
      [sy * cp, sy * sp * sr + cy * cr, sy * sp * cr - cy * sr],
      [-sp, cp * sr, cp * cr],
    ];
    double ph(int j) => r[0][j] * fw[0] + r[1][j] * fw[1] + r[2][j] * fw[2] + handAcc + 0.04 * gauss();

    if (t >= nextFix) {
      nextFix += 1;
      gpsSpeed = math.max(0, v + 0.3 * gauss());
      final e = x + 4 * gauss(), n = 4 * gauss();
      final east = e * math.cos(heading) - n * math.sin(heading), north = e * math.sin(heading) + n * math.cos(heading);
      gpsLat = lat0 + north / 111320;
      gpsLng = lng0 + east / (111320 * math.cos(lat0 * math.pi / 180));
    }
    samples.add(SensorSample(t, ph(0), ph(1), ph(2),
        dRoll + 0.01 * gauss(), dPitch + vehPitchRate + 0.01 * gauss(), dYaw + 0.01 * gauss(),
        speed: gpsSpeed, lat: gpsLat, lng: gpsLng));
    position.add(x);
    if (t > 3600) break; // safety
  }
  return Ride(vehicle, placement, samples, position, features);
}

class Score {
  int potholes = 0, found = 0, potholeDetections = 0, correct = 0;
  int breakers = 0, breakersAsPothole = 0, breakersAsBreaker = 0;
  double get precision => potholeDetections == 0 ? 1 : correct / potholeDetections;
  double get recall => potholes == 0 ? 1 : found / potholes;
  void addAll(Score o) {
    potholes += o.potholes; found += o.found; potholeDetections += o.potholeDetections; correct += o.correct;
    breakers += o.breakers; breakersAsPothole += o.breakersAsPothole; breakersAsBreaker += o.breakersAsBreaker;
  }

  @override
  String toString() => 'P=${(precision * 100).toStringAsFixed(1)}% R=${(recall * 100).toStringAsFixed(1)}% '
      '(potholes $found/$potholes, pothole detections $correct/$potholeDetections correct, '
      'breakers $breakers: $breakersAsPothole called pothole, $breakersAsBreaker called breaker)';
}

/// A detection matches a feature when the vehicle was between just before the
/// feature and a few metres past its rear axle crossing it.
Score score(Ride ride, List<Detection> ds) {
  final s = Score();
  final wb = specs[ride.vehicle]!.wheelbase;
  final t0 = ride.samples.first.t;
  RoadFeature? match(Detection d) {
    final i = ((d.t - t0) * _fs).round().clamp(0, ride.position.length - 1);
    final x = ride.position[i];
    for (final f in ride.features) {
      if (f.kind != FeatureKind.pothole && f.kind != FeatureKind.speedBreaker) continue;
      if (x >= f.x - 3 && x <= f.x + f.length + wb + 4) return f;
    }
    return null;
  }

  final hitP = <RoadFeature>{}, hitB = <RoadFeature>{};
  for (final d in ds) {
    final f = match(d);
    if (d.kind == BumpKind.pothole) {
      s.potholeDetections++;
      if (f?.kind == FeatureKind.pothole) { s.correct++; hitP.add(f!); }
      if (f?.kind == FeatureKind.speedBreaker) s.breakersAsPothole++;
    } else if (f?.kind == FeatureKind.speedBreaker) {
      hitB.add(f!);
    }
  }
  s.potholes = ride.features.where((f) => f.kind == FeatureKind.pothole).length;
  s.breakers = ride.features.where((f) => f.kind == FeatureKind.speedBreaker).length;
  s.found = hitP.length;
  s.breakersAsBreaker = hitB.length;
  return s;
}

List<Detection> runDetector(Ride ride, [DetectorConfig cfg = const DetectorConfig()]) {
  final det = PotholeDetector(cfg);
  for (final s in ride.samples) { det.add(s); }
  return det.detections;
}
