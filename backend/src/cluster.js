'use strict';
// Merge automatic pothole detections from many riders into confirmed potholes.
// One rider's phone is noisy (false bumps, ~4 m GPS error, repeat passes), so a
// spot counts only when several DIFFERENT reporters hit it.
// DBSCAN on lat/lng: points within epsM metres are neighbours; a cluster grows
// from points with >= minPts neighbours (itself included); a cluster is
// confirmed when >= minReporters distinct reporterIds called it a pothole AND
// they are at least half of its reporters (a speed breaker that some phones
// misread as a pothole is outvoted by the phones that read it right).
// Not wired to any route yet (see docs/pothole-detector.md).

const M_PER_DEG = 111_320;

function distM(a, b) {
  const x = (a.lng - b.lng) * M_PER_DEG * Math.cos(((a.lat + b.lat) / 2) * Math.PI / 180);
  return Math.hypot(x, (a.lat - b.lat) * M_PER_DEG);
}

/**
 * @param {{lat:number, lng:number, reporterId:string, kind?:'pothole'|'speedBreaker'}[]} detections
 *   kind defaults to 'pothole'.
 * @returns {{clusters: {lat:number, lng:number, detections:number, reporters:number, potholeReporters:number, radiusM:number, confirmed:boolean}[], noise:number}}
 *   clusters sorted by reporters, most first; noise = detections in no cluster.
 */
function clusterDetections(detections, { epsM = 8, minPts = 3, minReporters = 3 } = {}) {
  const pts = detections.filter((d) => Number.isFinite(d.lat) && Number.isFinite(d.lng)
    && Math.abs(d.lat) < 85 && d.reporterId != null);
  if (pts.length === 0) return { clusters: [], noise: 0 };

  // Grid of cells at least epsM wide everywhere in the data, so neighbours are
  // always in the 3x3 cells around a point.
  const maxLat = Math.max(...pts.map((p) => Math.abs(p.lat)));
  const cLat = epsM / M_PER_DEG, cLng = epsM / (M_PER_DEG * Math.cos(maxLat * Math.PI / 180));
  const cell = (p) => [Math.floor(p.lat / cLat), Math.floor(p.lng / cLng)];
  const grid = new Map();
  pts.forEach((p, i) => {
    const k = cell(p).join(',');
    if (!grid.has(k)) grid.set(k, []);
    grid.get(k).push(i);
  });
  const neighbours = (i) => {
    const [a, b] = cell(pts[i]), out = [];
    for (let da = -1; da <= 1; da++) for (let db = -1; db <= 1; db++) {
      for (const j of grid.get(`${a + da},${b + db}`) || []) if (distM(pts[i], pts[j]) <= epsM) out.push(j);
    }
    return out;
  };

  const NOISE = -1, label = new Array(pts.length); // undefined = not visited
  let next = 0;
  for (let i = 0; i < pts.length; i++) {
    if (label[i] !== undefined) continue;
    const n = neighbours(i);
    if (n.length < minPts) { label[i] = NOISE; continue; }
    const id = next++;
    label[i] = id;
    const queue = [...n];
    while (queue.length) {
      const j = queue.pop();
      if (label[j] === NOISE) label[j] = id; // border point
      if (label[j] !== undefined) continue;
      label[j] = id;
      const nj = neighbours(j);
      if (nj.length >= minPts) queue.push(...nj);
    }
  }

  const groups = Array.from({ length: next }, () => []);
  let noise = 0;
  pts.forEach((p, i) => (label[i] === NOISE ? noise++ : groups[label[i]].push(p)));
  const clusters = groups.map((g) => {
    const lat = g.reduce((s, p) => s + p.lat, 0) / g.length, lng = g.reduce((s, p) => s + p.lng, 0) / g.length;
    const reporters = new Set(g.map((p) => String(p.reporterId))).size;
    const potholeReporters = new Set(g.filter((p) => (p.kind ?? 'pothole') === 'pothole').map((p) => String(p.reporterId))).size;
    const radiusM = Math.max(...g.map((p) => distM(p, { lat, lng })));
    return { lat, lng, detections: g.length, reporters, potholeReporters, radiusM,
      confirmed: potholeReporters >= minReporters && potholeReporters * 2 >= reporters };
  });
  clusters.sort((a, b) => b.reporters - a.reporters);
  return { clusters, noise };
}

module.exports = { clusterDetections, distM };
