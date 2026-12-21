# trainbar — agent guide

macOS menu-bar app (SwiftUI `MenuBarExtra`, `.window` style) showing live train speed, position,
trail and route on a map — a "train radar" for the laptop. Single-file Swift, built with `swiftc`
(no Xcode project, no SwiftPM deps).

## Commands
- Build: `scripts/build.sh` → `build/TrainBar.app` (ad-hoc signed). Run: `open build/TrainBar.app`
- Mock train feed for testing off-train: `python3 scripts/mock_feed.py` (port 8787), then
  `TRAINBAR_FEED=http://127.0.0.1:8787 build/TrainBar.app/Contents/MacOS/TrainBar`

## Data sources (verified 2026-12-21 on Amtrak)
- Onboard GPS (Icomera, used by Amtrak and many EU operators):
  `GET https://www.ombord.info/api/jsonp/position/` → JSONP `({...});` with **string** fields:
  `time` (unix s), `age`, `latitude`, `longitude`, `altitude` (m), `speed` (**m/s**), `cmg` (course °),
  `satellites`, `mode`. Use **http://** (ATS exception in Info.plist): on congested train Wi-Fi
  (~5 s RTT, 60% loss) HTTPS handshakes time out while HTTP answers in ~1 s. Strip leading `(` and trailing `);` before JSON decode.
- Route/stops (needs internet, optional): Amtraker v3 `https://api-v3.amtraker.com/v3/trains`
  → `{ "<trainNum>": [Train] }`; Train has `routeName, trainNum, trainID, lat, lon, velocity (mph),
  heading, destName, origName, trainTimely, stations:[{name, code, schArr, arr, dep, status}]`.
  `https://api-v3.amtraker.com/v3/stations` → `{ "<code>": {name, code, lat, lon} }` (cache to disk).
  Decode leniently (all optional) — it is an unofficial API.

## Invariants
- Internally SI (m, m/s); convert at display. Display unit toggle mph / km/h (UserDefaults).
- Must work fully offline except map tiles: GPS + speed + own breadcrumb trail never depend on the internet.
- Trail persisted to `~/Library/Application Support/TrainBar/trail.json` (cap 20k points, drop
  points <15 m apart). Network calls: GPS every 3 s, Amtraker every 60 s, timeouts 4 s / 10 s.
- No third-party dependencies. macOS 14+ APIs only.

## Agent rules
- Touch only the files your task names. Don't commit. Report: files changed, build result,
  open issues — under 120 words.

## Storage budget (keep it small)
- Tiles: `~/Library/Caches/TrainBar/tiles/z/x/y.png`, LRU-pruned to 80 % of `tileCacheMB` (default 100,
  menu: 50/100/250, "Clear map cache"). OSM policy: cache viewed tiles, prefetch ≤3 tiles/fix, real UA.
- Trail ≤20k points (~0.5 MB), stations ~80 KB, trip stats = 2 doubles in UserDefaults.
- Every URLSession must be ephemeral with `urlCache = nil` (shared session cached MBs of Amtraker JSON).
- Map is `MKMapView` (NSViewRepresentable), not SwiftUI `Map` — the latter can't take a tile overlay.
