# Automatic pothole detection (prototype)

Status: works on synthetic data only. **Accuracy on real roads is UNVERIFIED.** Nothing is wired to the phone's sensors, the upload path or any API route.

## Parts

| Part | File | What it does |
|---|---|---|
| Ride generator | `app/test/detection/ride_simulator.dart` | Labelled synthetic Dhaka rides: cycle rickshaw, CNG and bus (quarter-car physics, two axles, tyre that can leave the road), phone on a mount or in a pocket, potholes, speed breakers (most drivers brake), rough patches, the rider handling the phone, 1 Hz GPS with noise. |
| Detector | `app/lib/detection/pothole_detector.dart` | Pure Dart, one sample at a time. Gravity-aligned vertical acceleration, band-pass, a speed-scaled trigger, rejection of rough patches (the peak must stand out from the road before and after it) and of phone handling (gyro), then shape votes for speed breaker against pothole: smooth, mirror-symmetric, starts upward, lifts the body, came after braking. Each `Detection` keeps its shape features so real rides can be labelled and re-tuned. |
| Clustering | `backend/src/cluster.js` | DBSCAN on lat/lng (8 m, grid index). A spot is confirmed when 3 or more **different** reporters called it a pothole and they are at least half of the reporters who detected a bump there. Without the half rule, a speed breaker that 13% of phones misread is confirmed as a pothole (tested). |

## Numbers (synthetic)

Thresholds were chosen on the tuning seeds. The held-out seeds are the number to quote. Each cell is 4 rides of 1.5 km.

| Vehicle | Placement | Precision | Recall |
|---|---|---|---|
| rickshaw | mount | 91.7% | 62.9% |
| rickshaw | pocket | 85.7% | 62.1% |
| CNG | mount | 84.2% | 97.0% |
| CNG | pocket | 89.7% | 89.7% |
| bus | mount | 94.1% | 97.0% |
| bus | pocket | 90.9% | 100.0% |
| **all (held-out)** | | **89.4%** | **84.9%** |
| all (tuning) | | 89.8% | 88.4% |

- The main error: a pothole crossed slowly (a rickshaw at 2 to 4 m/s) looks like a smooth hump, so it is called a speed breaker. 13% of speed breakers are called potholes.
- After clustering, the simulated city (30 riders, 20 potholes, 5 speed breakers) gives 100% precision and 100% recall for confirmed spots. This holds only while riders' errors are independent. On real roads they are not.
- The simulation and the detector were written together, so these numbers show that the logic is consistent. They do not show that it works on a road.

Run: `cd app && flutter test test/detection/` (prints the table) and `cd backend && node --test test/cluster.test.js`.

## Next step: real hardware

1. **Record before you detect.** Add a "ride recording" mode: `sensors_plus` accelerometer (with gravity) and gyroscope at a 10 ms sampling period, plus the `geolocator` position stream (already a dependency) for speed. Write raw CSV on the phone. A passenger taps "pothole" or "speed breaker" when the vehicle hits one. These taps are the labels.
2. **Collect 10 to 20 labelled rides** that cover rickshaw, CNG, bus and motorbike, mount and pocket, and at least two phone models. Low-end Android phones often give only 50 Hz or uneven timestamps: resample to a fixed rate before `PotholeDetector.add`, or set `DetectorConfig.sampleRateHz`.
3. **Replay the CSVs in `flutter test`** with a small loader next to `ride_simulator.dart`, and re-tune `DetectorConfig` and the vote weights against the tap labels. The synthetic thresholds are only a starting point.
4. **Only then run it live.** Detect on the phone, upload only detections (lat, lng, kind, time, an anonymous rotating reporter id), never raw traces. On Android this needs a foreground service while riding. Measure the battery cost.
5. **Backend route:** a batched, capped and rate-limited `POST /api/detections`, a table for detections, and a periodic job that runs `clusterDetections` over the last N days and creates or updates a report for each confirmed spot. Update `privacy.html` and the About screen in the same change (CODING_STANDARDS "Privacy copy"). One device can fake many reporter ids, so the min-reporters rule needs device attestation (judge.md, item 5) before anyone trusts it.

## Known limits

- DBSCAN can chain detections along a road where potholes are less than about 8 m apart into one long spot. `radiusM` shows this. Split large clusters if real data has them.
- Old detections never expire in `clusterDetections`. The caller must pass a time window, because a repaired pothole must drop out.
- A pothole that a rider sees and drives around is never detected. The detector does nothing below 1.5 m/s (traffic jams).
