'use strict';
const { test } = require('node:test');
const assert = require('node:assert');
const { clusterDetections, distM } = require('../src/cluster');

// Seeded RNG so the test is repeatable.
function rng(seed) {
  return () => { seed = (seed + 0x6d2b79f5) | 0; let t = Math.imul(seed ^ (seed >>> 15), 1 | seed); t ^= t + Math.imul(t ^ (t >>> 7), 61 | t); return ((t ^ (t >>> 14)) >>> 0) / 2 ** 32; };
}
const LAT = 23.78, LNG = 90.40, M = 111_320;
function near(r, at, sigmaM, reporterId) { // Gaussian GPS error
  const g = () => Math.sqrt(-2 * Math.log(1 - r())) * Math.cos(2 * Math.PI * r());
  return { lat: at.lat + (g() * sigmaM) / M, lng: at.lng + (g() * sigmaM) / (M * Math.cos(at.lat * Math.PI / 180)), reporterId };
}
const east = (m) => ({ lat: LAT, lng: LNG + m / (M * Math.cos(LAT * Math.PI / 180)) });

test('many riders around one pothole merge into one confirmed spot; two riders stay unconfirmed', () => {
  const r = rng(1), d = [];
  for (let k = 0; k < 5; k++) d.push(near(r, east(0), 4, `rider${k}`), near(r, east(0), 4, `rider${k}`));
  for (let k = 0; k < 2; k++) for (let n = 0; n < 2; n++) d.push(near(r, east(60), 4, `other${k}`));
  const { clusters } = clusterDetections(d);
  assert.strictEqual(clusters.length, 2);
  assert.deepStrictEqual(clusters.map((c) => [c.reporters, c.confirmed]), [[5, true], [2, false]]);
  assert.ok(distM(clusters[0], east(0)) < 3, 'centre within 3 m of the pothole');
});

test('one rider passing the same spot many times is not confirmation', () => {
  const r = rng(2), d = [];
  for (let n = 0; n < 8; n++) d.push(near(r, east(0), 3, 'same-phone'));
  const { clusters } = clusterDetections(d);
  assert.strictEqual(clusters.length, 1);
  assert.strictEqual(clusters[0].confirmed, false);
});

test('scattered one-off false bumps are noise', () => {
  const d = [0, 40, 80, 120, 160].map((m, k) => ({ ...east(m), reporterId: `r${k}` }));
  assert.deepStrictEqual(clusterDetections(d), { clusters: [], noise: 5 });
});

test('a speed breaker most phones read right is not confirmed as a pothole', () => {
  const r = rng(5), d = [];
  for (let k = 0; k < 4; k++) d.push(near(r, east(0), 3, `wrong${k}`));
  for (let k = 0; k < 6; k++) d.push({ ...near(r, east(0), 3, `right${k}`), kind: 'speedBreaker' });
  const [c] = clusterDetections(d).clusters;
  assert.deepStrictEqual([c.reporters, c.potholeReporters, c.confirmed], [10, 4, false]);
});

test('two potholes 25 m apart stay separate', () => {
  const r = rng(3), d = [];
  for (let k = 0; k < 6; k++) d.push(near(r, east(0), 3, `a${k}`), near(r, east(25), 3, `b${k}`));
  const { clusters } = clusterDetections(d);
  assert.strictEqual(clusters.filter((c) => c.confirmed).length, 2);
});

test('bad input is skipped, empty input is fine', () => {
  assert.deepStrictEqual(clusterDetections([]), { clusters: [], noise: 0 });
  const d = [{ lat: NaN, lng: 90, reporterId: 'x' }, { lat: 23, lng: 90 }, { lat: 'a', lng: 1, reporterId: 'y' }];
  assert.deepStrictEqual(clusterDetections(d), { clusters: [], noise: 0 });
});

test('simulated city: per-ride detector errors vanish after merging', () => {
  // 20 potholes along 2 km of road, 30 riders. Each rider detects a pothole
  // with p = 0.85 (the detector's held-out synthetic recall) and adds false
  // bumps anywhere on the road so its precision is about 0.89. GPS error 4 m.
  // 5 speed breakers: each rider calls one a pothole with p = 0.13 and a
  // breaker with p = 0.34 (held-out synthetic rates); those are the dangerous,
  // repeatable false positives.
  const r = rng(4), potholes = Array.from({ length: 20 }, (_, i) => east(50 + i * 95 + r() * 40));
  const breakers = Array.from({ length: 5 }, (_, i) => east(95 + i * 380));
  const d = [];
  for (let k = 0; k < 30; k++) {
    for (const p of potholes) if (r() < 0.85) d.push(near(r, p, 4, `rider${k}`));
    for (let n = 0; n < 2; n++) d.push(near(r, east(r() * 2000), 4, `rider${k}`));
    for (const b of breakers) {
      const x = r();
      if (x < 0.13) d.push(near(r, b, 4, `rider${k}`));
      else if (x < 0.47) d.push({ ...near(r, b, 4, `rider${k}`), kind: 'speedBreaker' });
    }
  }
  const { clusters } = clusterDetections(d);
  const confirmed = clusters.filter((c) => c.confirmed);
  const hit = new Set(), real = confirmed.filter((c) => {
    const i = potholes.findIndex((p) => distM(c, p) < 10);
    if (i >= 0) hit.add(i);
    return i >= 0;
  });
  const precision = real.length / confirmed.length, recall = hit.size / potholes.length;
  console.log(`confirmed spots: precision ${(precision * 100).toFixed(1)}% recall ${(recall * 100).toFixed(1)}% (${confirmed.length} confirmed, ${clusters.length - confirmed.length} unconfirmed)`);
  assert.ok(precision >= 0.95 && recall >= 0.95);
  assert.strictEqual(real.length, hit.size, 'no pothole split into two confirmed spots');
});
