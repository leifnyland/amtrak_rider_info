# PLAN

## T1 — App (Sonnet) — `Sources/TrainBar.swift`
One file, ~300 lines. Pieces:
1. `Fix` struct (lat, lon, alt, speed m/s, course, time, sats). `FeedClient` fetching Icomera JSONP
   (base URL from env `TRAINBAR_FEED`, default `https://www.ombord.info`, path `/api/jsonp/position/`).
2. `TrainStore: ObservableObject` (@MainActor): latest fix, `online` flag (last fix <15 s old),
   trail `[CLLocationCoordinate2D]` (persist per CLAUDE.md, with a "Clear trail" action),
   max speed this session, Amtraker match.
3. Amtraker: every 60 s fetch trains; choose train nearest to our fix within 5 km (tie-break:
   |velocity − our mph|). Manual override: train number text field (UserDefaults `trainNum`).
   Fetch stations once and cache to `stations.json` in the same dir. Expose route name, number,
   destination, timeliness, next stop (first station whose `status` != "Departed") with ETA from
   `arr`/`schArr` (ISO8601 with offset), and route station coordinates for the train's stations.
4. UI: `MenuBarExtra` label = SF symbol `tram.fill` + speed text (`72 mph`, or `—` if offline).
   Window (≈360×520): big speed + unit toggle; row: heading (compass letters), altitude, sats, max;
   train card (route, #num → dest, next stop + ETA, on-time/late) when matched; `Map` with
   `MapPolyline` of station coordinates (gray, dashed if possible) + trail (blue, 4pt) + current
   position annotation (rotated `location.north.fill` by course); follow mode toggle that keeps the
   camera centred on us; footer: data age, "Clear trail", "Quit".
5. `LSUIElement` behaviour: `NSApp.setActivationPolicy(.accessory)` at launch.
Acceptance: `scripts/build.sh` compiles with zero errors; with mock feed the label shows a speed
and the trail grows.

## T2 — Tooling (Haiku) — `scripts/build.sh`, `scripts/mock_feed.py`, `Info.plist`
- `Info.plist`: bundle id `local.trainbar`, name TrainBar, `LSUIElement` true, min macOS 14.
- `build.sh`: `swiftc -O -parse-as-library -target arm64-apple-macos14 Sources/*.swift -o
  build/TrainBar.app/Contents/MacOS/TrainBar`, copy Info.plist, `codesign -s - --force`. set -euo pipefail.
- `mock_feed.py`: stdlib http.server on 127.0.0.1:8787 serving `/api/jsonp/position/` in the exact
  Icomera JSONP format (string fields), simulating a train moving NE from Alexandria VA
  (38.8055,-77.0865) toward DC at 0→35 m/s, advancing with wall-clock time.

## T3 — Offline tile cache + bounded storage (Sonnet) — `Sources/TrainBar.swift` only
Context: SwiftUI `Map` (MapKit tiles) fails on congested train Wi-Fi and can't be cached. Replace it
with `MKMapView` via `NSViewRepresentable` + a caching `MKTileOverlay`. **CLT-only toolchain: no
`@State`/`@Observable` macros** (state lives in `TrainStore` as `@Published`, or in the Coordinator).
1. `TileCache` (`MKTileOverlay` subclass, `canReplaceMapContent = true`, URL template
   `https://tile.openstreetmap.org/{z}/{x}/{y}.png`, maximumZ 17). `loadTile`: serve from disk
   `~/Library/Caches/TrainBar/tiles/z/x/y.png` if present (touch mtime on read = LRU); else fetch with
   a dedicated `URLSession` (ephemeral config, `urlCache = nil`, timeout 15 s, max 4 connections/host,
   header `User-Agent: TrainBar/0.1 (personal, non-commercial)`), write to disk, return. Failures return
   the error (MapKit retries later). Re-fetch tiles older than 30 days when online, but serve stale on failure.
2. Size cap: UserDefaults `tileCacheMB` (default 100). `prune()` on a background queue: at launch and
   every 200 writes; if total > cap, delete least-recently-modified files down to 80% of cap.
   Expose `sizeBytes` (computed on prune) to the store for the UI.
3. Look-ahead prefetch (OSM policy: no bulk downloading — keep it tiny): on each GPS fix with
   speed > 5 m/s, for the map's current integer zoom only, prefetch the tiles containing the points
   2, 5 and 10 km ahead along `cmg` (≤3 tiles per fix, skip cached ones, skip if a prefetch is in flight).
4. `MapView: NSViewRepresentable` replicating the current map: route polyline (gray dashed),
   trail polyline (blue 4pt), current-position annotation (red arrow rotated by course), nearby
   station annotations (small gray dot + name label). Follow mode: when `store.follow`, recenter only
   if position drifts >20% of the visible span from centre; keep the user's zoom; initial span ≈ 20 km.
   Turn `store.follow` off when the user drags/zooms (regionWillChange with a gesture recogniser state
   check, or `animated == false` heuristic — pick something that works). Update overlays/annotations
   efficiently (don't rebuild all every second; only on trail/route/station changes). Add the OSM
   attribution "© OpenStreetMap contributors" as a small label over the map (required by licence).
5. Storage hygiene elsewhere: `Feed.data` must use an ephemeral session with `urlCache = nil` (the
   shared session was caching 1–2 MB Amtraker responses). Trail cap stays 20k points (~0.5 MB).
6. UI footer: add a `Menu` "Cache 34 MB" with items: cap 50 / 100 / 250 MB (checkmark current),
   "Clear map cache". Keep existing Follow / New trip / Quit. Remove the SwiftUI `Map` code and the
   `camera`/`camCenter`/`camDistance` store fields if no longer used.
Acceptance: `scripts/build.sh` zero errors and zero warnings.
