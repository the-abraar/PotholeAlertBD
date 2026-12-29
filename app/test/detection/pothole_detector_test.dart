import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:potholealert_app/detection/pothole_detector.dart';

import 'ride_simulator.dart';

/// 3 vehicles x 2 placements x 4 rides of 1.5 km. Prints a table per cell.
Score runSet(int seedBase, String label) {
  final total = Score();
  for (final v in Vehicle.values) {
    for (final p in Placement.values) {
      final cell = Score();
      for (var seed = 0; seed < 4; seed++) {
        final ride = simulateRide(seedBase + seed * 31 + v.index * 7 + p.index, v, p);
        cell.addAll(score(ride, runDetector(ride)));
      }
      // ignore: avoid_print
      print('$label ${v.name.padRight(8)} ${p.name.padRight(6)} $cell');
      total.addAll(cell);
    }
  }
  // ignore: avoid_print
  print('$label ALL             $total');
  return total;
}

/// Phone lying flat (z up) at a steady [speed], plus optional extra vertical
/// acceleration and gyro rate.
List<SensorSample> flatRide(double seconds, double speed,
        {double Function(double t)? vert, double Function(double t)? gyro}) =>
    [
      for (var i = 0; i < seconds * 100; i++)
        SensorSample(i / 100, 0, 0, 9.81 + (vert?.call(i / 100) ?? 0), gyro?.call(i / 100) ?? 0, 0, 0,
            speed: speed, lat: 23.8, lng: 90.4),
    ];

List<Detection> detect(List<SensorSample> ss) {
  final d = PotholeDetector();
  for (final s in ss) { d.add(s); }
  return d.detections;
}

// 60 ms drop of 6 m/s², then a 15 m/s² impact, at t = 10 s.
double jolt(double t) => t > 10 && t < 10.06 ? -6 : (t >= 10.06 && t < 10.1 ? 15 : 0);

void main() {
  // Thresholds were picked on the tuning seeds; the held-out seeds are the
  // honest number. Both are synthetic: real-road accuracy is UNVERIFIED.
  test('precision/recall on the synthetic Dhaka set (tuning seeds)', () {
    final s = runSet(0, 'tune');
    expect(s.precision, greaterThanOrEqualTo(0.85));
    expect(s.recall, greaterThanOrEqualTo(0.85));
  });

  test('precision/recall on held-out synthetic rides', () {
    final s = runSet(1000, 'held');
    expect(s.precision, greaterThanOrEqualTo(0.85));
    expect(s.recall, greaterThanOrEqualTo(0.80));
  });

  test('a smooth road gives no detections', () {
    expect(detect(flatRide(30, 6)), isEmpty);
  });

  test('a sharp drop-then-impact at speed is a pothole', () {
    expect(detect(flatRide(15, 6, vert: jolt)).map((x) => x.kind), [BumpKind.pothole]);
  });

  test('nothing is detected below minSpeed (stopped, jam, walking)', () {
    expect(detect(flatRide(15, 1, vert: jolt)), isEmpty);
  });

  test('a smooth symmetric up-down hump is a speed breaker', () {
    // Half-cosine hump crossed in 0.8 s: + (pushed up), - (over the top), +.
    double hump(double t) => t > 10 && t < 10.8 ? 8 * math.cos(2 * math.pi * (t - 10) / 0.8) : 0;
    expect(detect(flatRide(15, 3, vert: hump)).map((x) => x.kind), [BumpKind.speedBreaker]);
  });

  test('the same jolt while the phone is being handled is ignored', () {
    double twist(double t) => t > 9.5 && t < 10.5 ? 4 : 0;
    expect(detect(flatRide(15, 6, vert: jolt, gyro: twist)), isEmpty);
  });
}
