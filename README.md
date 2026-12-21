# TrainBar — live train info in your Mac menu bar

A small macOS menu-bar app for train passengers. Connect to the train's Wi‑Fi and it shows:

- **Current speed** in the menu bar (mph or km/h), from the train's own GPS
- **Heading, altitude, GPS satellite count, top speed**
- **Trip stats**: distance travelled, elapsed time, average speed (stops included)
- **Trip history**: press **End trip** to save a trip, then view it on the map later or export it as GPX
- **Train info** (Amtrak): route name, train number, destination, next stop and ETA, on‑time status
- **Map** with your live position, the track you've covered, the train's route and nearby stations,
  which **keeps working in dead zones** using map tiles cached on disk

It is a single Swift file with no dependencies and no account or sign‑up. Nothing about you is sent anywhere
(see [Privacy](#privacy)).

> Unofficial. Not affiliated with Amtrak, Icomera or OpenStreetMap.

## Which trains work?

| Train | Speed / GPS / map | Train number, stops, delays |
|---|---|---|
| **Amtrak** (onboard Wi‑Fi) | ✅ | ✅ (needs internet via the train Wi‑Fi) |
| Other trains with **Icomera** Wi‑Fi (several European and other operators) | ✅ probably — untested | ❌ |
| Other trains | ❌ | ❌ |

It reads position and speed from the onboard Wi‑Fi router's local status page, `http://www.ombord.info`,
which only exists while you're connected to an Icomera train network. Off the train the app shows “No data”.

## Requirements

- macOS 14 (Sonoma) or newer, Apple Silicon or Intel
- Apple's Command Line Tools (free, ~1 GB) to build it. Full Xcode also works but isn't needed.

## Install

Do this **before your trip**, while you have a normal internet connection.

### Option A: download (easiest)

1. Download `TrainBar-x.y.z.zip` from the [latest release](https://github.com/leifnyland/amtrak_rider_info/releases/latest)
   and double‑click it to unzip.
2. Drag **TrainBar.app** into your **Applications** folder.
3. The app isn't signed with a paid Apple developer certificate, so macOS blocks it the first time. Open
   **Terminal** and run this once:
   ```bash
   xattr -dr com.apple.quarantine /Applications/TrainBar.app
   ```
   (Or try to open it, then go to System Settings → Privacy & Security and click **Open Anyway**.)
4. Open TrainBar from Applications.

### Option B: build from source

```bash
# 1. Install Apple's compiler if you don't have it (a dialog pops up; click Install)
xcode-select --install

# 2. Download and build
git clone https://github.com/leifnyland/amtrak_rider_info.git
cd amtrak_rider_info
scripts/build.sh

# 3. Move it to Applications and start it
mv build/TrainBar.app /Applications/
open /Applications/TrainBar.app
```

A tram icon 🚊 appears in the menu bar (there's no Dock icon). Click it to open the panel.

**Start automatically:** System Settings → General → Login Items → **+** → choose TrainBar.

**Update:** `git pull && scripts/build.sh`, then replace the app in Applications.

## Using it

1. Board the train and join its Wi‑Fi (Amtrak: **AmtrakConnect**). If a sign‑in page pops up, accept it.
2. Within a few seconds the menu bar shows your speed, e.g. `🚊 108 mph`. `—` means no GPS data yet.
3. Click the icon for the full panel.

| Control | What it does |
|---|---|
| **mph / km/h** | Display units |
| **Train #** | Leave empty to auto‑detect your train. If it guesses wrong (busy corridors like DC–NYC), type your train number, e.g. `80` for the northbound Carolinian. **Clear it after your trip.** |
| Map: **scroll** or **+ / −** | Zoom (two-finger scroll on a trackpad, or mouse wheel). Drag to pan. |
| **Follow** | Keep the map centred on the train. Dragging the map turns it off; tick it to snap back. |
| **Cache N MB** | Map cache size limit (50 / 100 / 250 MB) and **Clear map cache** |
| **End trip** | Saves the trip to the **Trips** tab (route, train, distance, time, average/top speed), then starts a fresh one |
| **Trips** tab | Saved trips: **Show on map** (purple line), **Export GPX** (to Downloads, opens in Google Earth, Strava, etc.), 🗑 delete |
| **Quit** | Quits the app (it saves your trail first) |

Map legend: **red arrow** = you · **blue line** = where you've been · **grey dashed line** = the
train's scheduled route · **grey pins** = stations.

## Good to know

- **Train Wi‑Fi is slow.** GPS/speed come from the router on the train itself, so they keep working in
  tunnels and dead zones. The train info and map tiles need real internet and update when they can.
- **Offline map:** every map area you view is saved to disk, and the app quietly fetches a few tiles ahead
  of the train. To prepare for a known dead zone, open the panel and zoom around that area while you still
  have signal.
- **Train info lags.** Amtrak's public positions trail the real train by a few minutes, which is why
  auto‑detect can pick a nearby train. Typing the number fixes it.
- **Closing the lid** pauses the app. When you reopen it, the gap is bridged with a straight line and that
  distance is still counted (unless the gap is over 3 hours, which is treated as a new trip). Trip time keeps running.
- **Trip average** counts stops: it's total distance ÷ time since the trip started. Press **End trip** when you
  arrive, so the next trip starts clean.

## Troubleshooting

| Symptom | Fix |
|---|---|
| Menu bar shows `—` / panel says “No data” | Make sure you're on the train Wi‑Fi (and through its sign‑in page). Open <http://www.ombord.info/api/jsonp/position/> in a browser: if it shows latitude/longitude, the app will work once the Wi‑Fi responds. If not, your train doesn't have a compatible system. |
| Speed shows but no train name | No internet on the train Wi‑Fi right now, or auto‑detect hasn't matched yet (updates every minute). Type the train number. |
| Wrong train | Type your train number in **Train #** (it's on your ticket). |
| Map is blank | No internet and nothing cached for that area. Position, trail and stations still draw on top. |
| “TrainBar can't be opened” | If you copied a built app from someone else, macOS quarantines it: `xattr -dr com.apple.quarantine /Applications/TrainBar.app`. Building it yourself avoids this. |
| Build error about `xcrun` / `swiftc` | Run `xcode-select --install`, then build again. |

## Privacy

- **Position and speed** are read from the router on the train. That request stays on the train's network.
- **Train info** comes from the public [Amtraker API](https://amtraker.com), which returns every active
  Amtrak train. The app picks yours locally, so your location is never sent.
- **Map tiles** come from [OpenStreetMap](https://www.openstreetmap.org). Like any map, the tiles requested
  reveal roughly which area you're viewing.
- No analytics, no accounts, no tracking.

## Disk usage and uninstall

| Data | Location | Size |
|---|---|---|
| Map tiles | `~/Library/Caches/TrainBar/` | ≤ the limit you set (default 100 MB). The least recently used tiles are deleted first. |
| Trail, station list, saved trips | `~/Library/Application Support/TrainBar/` | ~1 MB, plus ~35 KB per saved trip (max 100 trips, ~3.5 MB) |
| Settings + trip totals | `defaults read local.trainbar` | a few bytes |

Uninstall completely:

```bash
rm -rf /Applications/TrainBar.app ~/Library/Caches/TrainBar ~/Library/Application\ Support/TrainBar
defaults delete local.trainbar
```

## For developers

- Everything is in `Sources/TrainBar.swift` (SwiftUI `MenuBarExtra` + `MKMapView` with a caching
  `MKTileOverlay`). It's built with plain `swiftc` by `scripts/build.sh`, with no Xcode project.
- Test off the train with a simulated feed:
  ```bash
  python3 scripts/mock_feed.py &        # fake train leaving Alexandria, VA
  TRAINBAR_FEED=http://127.0.0.1:8787 build/TrainBar.app/Contents/MacOS/TrainBar
  ```
- `CLAUDE.md` and `docs/PLAN.md` hold the design notes and data‑source formats. They were written for AI
  coding agents, and people can read them too.

## Credits

Map data © [OpenStreetMap contributors](https://www.openstreetmap.org/copyright) (ODbL). Train data from
[Amtraker](https://amtraker.com). GPS from the onboard Icomera system.

## License

[MIT](LICENSE) © 2026 Leif Nyland. You may use, modify and redistribute this freely, including
commercially, as long as you keep the copyright notice and license text with it.
