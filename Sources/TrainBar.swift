import SwiftUI
import MapKit
import AppKit

// MARK: - Models

struct Fix {
    var lat, lon, alt, speed, course: Double   // speed in m/s
    var time: Date
    var sats: Int
    var coord: CLLocationCoordinate2D { .init(latitude: lat, longitude: lon) }
}

/// Decodes a number that may arrive as a JSON number or a string.
struct Flex: Decodable {
    let v: Double?
    init(from d: Decoder) throws {
        let c = try d.singleValueContainer()
        v = (try? c.decode(Double.self)) ?? (try? c.decode(String.self)).flatMap { Double($0) }
    }
}

/// Lenient field access for the unofficial Amtraker API: a type mismatch yields nil instead of failing the whole decode.
extension KeyedDecodingContainer {
    func str(_ k: Key) -> String? {
        if let s = (try? decodeIfPresent(String.self, forKey: k)) ?? nil { return s }
        guard let d = (try? decodeIfPresent(Double.self, forKey: k)) ?? nil else { return nil }
        return d == d.rounded() ? String(Int(d)) : String(d)
    }
    func num(_ k: Key) -> Double? { (try? decodeIfPresent(Flex.self, forKey: k))?.v }
}

struct Stop: Decodable {
    var name, code, schArr, arr, dep, status: String?
    enum CodingKeys: CodingKey { case name, code, schArr, arr, dep, status }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        name = c.str(.name); code = c.str(.code); schArr = c.str(.schArr); arr = c.str(.arr); dep = c.str(.dep); status = c.str(.status)
    }
}
struct Train: Decodable {
    var routeName, trainNum, trainID, destName, origName, trainTimely, heading: String?
    var lat, lon, velocity: Flex?
    var stations: [Stop]?
    enum CodingKeys: CodingKey { case routeName, trainNum, trainID, destName, origName, trainTimely, heading, lat, lon, velocity, stations }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        routeName = c.str(.routeName); trainNum = c.str(.trainNum); trainID = c.str(.trainID)
        destName = c.str(.destName); origName = c.str(.origName); trainTimely = c.str(.trainTimely); heading = c.str(.heading)
        lat = try? c.decodeIfPresent(Flex.self, forKey: .lat); lon = try? c.decodeIfPresent(Flex.self, forKey: .lon)
        velocity = try? c.decodeIfPresent(Flex.self, forKey: .velocity)
        stations = try? c.decodeIfPresent([Stop].self, forKey: .stations)
    }
}
struct Station: Codable {
    var name: String?; var code: String?; var lat: Double; var lon: Double
    enum CodingKeys: CodingKey { case name, code, lat, lon }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: CodingKeys.self)
        name = c.str(.name); code = c.str(.code)
        guard let la = c.num(.lat), let lo = c.num(.lon) else { throw DecodingError.dataCorruptedError(forKey: .lat, in: c, debugDescription: "no coords") }
        lat = la; lon = lo
    }
}
/// Decodes a dictionary, silently skipping entries that fail (e.g. stations without coordinates).
struct Lossy<T: Decodable>: Decodable {
    var dict: [String: T] = [:]
    struct K: CodingKey { var stringValue: String; init(stringValue s: String) { stringValue = s }; var intValue: Int? { nil }; init?(intValue: Int) { nil } }
    init(from d: Decoder) throws {
        let c = try d.container(keyedBy: K.self)
        for k in c.allKeys { if let v = try? c.decode(T.self, forKey: k) { dict[k.stringValue] = v } }
    }
}

/// A finished trip. Trail is downsampled to ≤1,500 points (~35 KB), and at most 100 trips are kept.
struct SavedTrip: Codable, Identifiable {
    var id = UUID()
    var start, end: Date
    var distance: Double        // m
    var maxSpeed: Double        // m/s
    var train, from, to: String?
    var points: [[Double]]      // [lat, lon]
    var avg: Double { distance / max(1, end.timeIntervalSince(start)) }
    var title: String { [from, to].compactMap { $0 }.joined(separator: " → ").nonEmpty ?? train ?? "Trip" }
}
extension String { var nonEmpty: String? { isEmpty ? nil : self } }

// MARK: - Networking

enum Feed {
    static let base = ProcessInfo.processInfo.environment["TRAINBAR_FEED"] ?? "http://www.ombord.info"   // plain HTTP: served by the train router; TLS handshakes time out on congested Wi-Fi

    /// Ephemeral, no URLCache: the shared session silently cached every 1–2 MB Amtraker response on disk.
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral; c.urlCache = nil; return URLSession(configuration: c)
    }()

    static func data(_ url: String, timeout: TimeInterval) async throws -> Data {
        var req = URLRequest(url: URL(string: url)!)
        req.timeoutInterval = timeout
        return try await session.data(for: req).0
    }

    static func fix() async throws -> Fix {
        var s = String(decoding: try await data(base + "/api/jsonp/position/", timeout: 8), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("(") { s.removeFirst() }
        if s.hasSuffix(";") { s.removeLast() }
        if s.hasSuffix(")") { s.removeLast() }
        guard let o = try JSONSerialization.jsonObject(with: Data(s.utf8)) as? [String: Any] else { throw URLError(.cannotParseResponse) }
        func num(_ k: String) -> Double? { (o[k] as? Double) ?? (o[k] as? String).flatMap { Double($0) } }
        guard let la = num("latitude"), let lo = num("longitude") else { throw URLError(.cannotParseResponse) }
        return Fix(lat: la, lon: lo, alt: num("altitude") ?? 0, speed: max(0, num("speed") ?? 0),
                   course: num("cmg") ?? 0, time: Date(timeIntervalSince1970: num("time") ?? Date().timeIntervalSince1970),
                   sats: Int(num("satellites") ?? 0))
    }
}

// MARK: - Offline tile cache

/// OSM raster tiles cached on disk (LRU by mtime, size-capped). Serves cached/stale tiles when offline.
final class TileCache: MKTileOverlay, @unchecked Sendable {
    static let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("TrainBar/tiles")
    static let io = DispatchQueue(label: "trainbar.tiles")          // serialises prune/clear/counters
    static let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.urlCache = nil; c.timeoutIntervalForRequest = 15; c.httpMaximumConnectionsPerHost = 4
        c.httpAdditionalHeaders = ["User-Agent": "TrainBar/0.1 (personal, non-commercial)"]
        return URLSession(configuration: c)
    }()
    nonisolated(unsafe) static var sizeBytes = 0     // as of last prune (+ writes since)
    nonisolated(unsafe) static var lastZ = 12        // zoom MapKit last asked for; used by prefetch
    nonisolated(unsafe) static var writes = 0
    nonisolated(unsafe) static var prefetching = false
    static var capMB: Int { let v = UserDefaults.standard.integer(forKey: "tileCacheMB"); return v > 0 ? v : 100 }

    init() {
        super.init(urlTemplate: "https://tile.openstreetmap.org/{z}/{x}/{y}.png")
        canReplaceMapContent = true; maximumZ = 17
    }

    override func loadTile(at p: MKTileOverlayPath, result: @escaping (Data?, Error?) -> Void) {
        Self.lastZ = p.z
        Self.fetch(z: p.z, x: p.x, y: p.y, result)
    }

    static func file(_ z: Int, _ x: Int, _ y: Int) -> URL { dir.appendingPathComponent("\(z)/\(x)/\(y).png") }

    static func fetch(z: Int, x: Int, y: Int, _ done: @escaping (Data?, Error?) -> Void) {
        let f = file(z, x, y), fm = FileManager.default
        let cached = try? Data(contentsOf: f)
        if let cached {
            let created = (try? fm.attributesOfItem(atPath: f.path))?[.creationDate] as? Date ?? .distantPast
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: f.path)   // mark recently used
            if Date().timeIntervalSince(created) < 30 * 86_400 { done(cached, nil); return }
        }
        session.dataTask(with: URL(string: "https://tile.openstreetmap.org/\(z)/\(x)/\(y).png")!) { d, r, e in
            guard let d, (r as? HTTPURLResponse)?.statusCode == 200 else {
                if let cached { done(cached, nil) } else { done(nil, e ?? URLError(.badServerResponse)) }   // stale beats nothing
                return
            }
            try? fm.createDirectory(at: f.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? d.write(to: f, options: .atomic)
            done(d, nil)
            io.async { sizeBytes += d.count; writes += 1; if writes % 200 == 0 || sizeBytes > capMB << 20 { prune() } }
        }.resume()
    }

    /// Call on `io`. Deletes least-recently-used tiles down to 80 % of the cap.
    static func prune() {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .totalFileAllocatedSizeKey, .isRegularFileKey]
        var files: [(url: URL, used: Date, size: Int)] = []
        for case let u as URL in FileManager.default.enumerator(at: dir, includingPropertiesForKeys: keys) ?? .init() {
            guard let v = try? u.resourceValues(forKeys: Set(keys)), v.isRegularFile == true else { continue }
            files.append((u, v.contentModificationDate ?? .distantPast, v.totalFileAllocatedSize ?? 0))
        }
        var total = files.reduce(0) { $0 + $1.size }
        let cap = capMB << 20
        if total > cap {
            for f in files.sorted(by: { $0.used < $1.used }) where total > cap * 8 / 10 {
                try? FileManager.default.removeItem(at: f.url); total -= f.size
            }
        }
        sizeBytes = total
    }

    static func clear() { io.async { try? FileManager.default.removeItem(at: dir); sizeBytes = 0 } }

    /// Look-ahead (OSM policy forbids bulk downloads, so ≤3 tiles): tiles 2/5/10 km ahead at the current zoom.
    static func prefetch(ahead f: Fix) {
        io.async {
            guard !prefetching else { return }
            let z = lastZ, n = pow(2.0, Double(z)), brg = f.course * .pi / 180
            let paths: [(Int, Int, Int)] = [2_000.0, 5_000, 10_000].map { d in
                let lat = f.lat + d * cos(brg) / 111_320
                let lon = f.lon + d * sin(brg) / (111_320 * cos(f.lat * .pi / 180))
                let x = Int((lon + 180) / 360 * n)
                let y = Int((1 - asinh(tan(lat * .pi / 180)) / .pi) / 2 * n)
                return (z, x, y)
            }.filter { !FileManager.default.fileExists(atPath: file($0.0, $0.1, $0.2).path) }
            guard !paths.isEmpty else { return }
            prefetching = true
            let g = DispatchGroup()
            for p in paths { g.enter(); fetch(z: p.0, x: p.1, y: p.2) { _, _ in g.leave() } }
            g.notify(queue: io) { prefetching = false }
        }
    }
}

// MARK: - Store

@MainActor
final class TrainStore: ObservableObject {
    @Published var fix: Fix?
    @Published var lastOK: Date?
    @Published var now = Date()
    @Published var trail: [CLLocationCoordinate2D] = []
    @Published var maxSpeed = UserDefaults.standard.double(forKey: "maxSpeed")   // m/s, persisted per trip
    var lastPointTime = UserDefaults.standard.double(forKey: "lastPointTime")      // unix s of trail.last
    // Trip totals (persisted; reset by "New trip"). Average includes stops: distance / wall-clock time.
    @Published var tripStart = UserDefaults.standard.double(forKey: "tripStart")   // unix s, 0 = not started
    @Published var tripDist = UserDefaults.standard.double(forKey: "tripDist")     // metres
    var tripTime: Double { tripStart > 0 ? max(0, now.timeIntervalSince1970 - tripStart) : 0 }
    var tripAvg: Double { tripTime > 60 ? tripDist / tripTime : 0 }   // m/s
    @Published var train: Train?
    @Published var stations: [String: Station] = [:]
    @AppStorage("trainNum") var trainNum = ""
    // Held here (not @State) because the SwiftUI @State macro plugin is absent on CLT-only toolchains.
    @Published var follow = true
    @Published var tab = 0                       // 0 live, 1 trips
    @Published var trips: [SavedTrip] = []
    @Published var shownTrip: SavedTrip?         // saved trip drawn on the live map
    var tripsURL: URL { Self.dir.appendingPathComponent("trips.json") }
    @Published var cacheMB = 0

    nonisolated static let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("TrainBar")
    var trailURL: URL { Self.dir.appendingPathComponent("trail.json") }
    var stationsURL: URL { Self.dir.appendingPathComponent("stations.json") }
    var unsaved = 0

    var online: Bool { lastOK.map { now.timeIntervalSince($0) < 15 } ?? false }

    init() {
        try? FileManager.default.createDirectory(at: Self.dir, withIntermediateDirectories: true)
        if let d = try? Data(contentsOf: trailURL), let a = try? JSONDecoder().decode([[Double]].self, from: d) {
            trail = a.filter { $0.count == 2 }.map { .init(latitude: $0[0], longitude: $0[1]) }
        }
        if let d = try? Data(contentsOf: tripsURL), let t = try? JSONDecoder().decode([SavedTrip].self, from: d) { trips = t }
        if let d = try? Data(contentsOf: stationsURL), let s = try? JSONDecoder().decode([String: Station].self, from: d) { stations = s }
        Task { while true { await pollGPS(); try? await Task.sleep(for: .seconds(3)) } }
        Task { while true { await pollAmtraker(); try? await Task.sleep(for: .seconds(60)) } }
        Task { while true { now = Date(); cacheMB = TileCache.sizeBytes >> 20; try? await Task.sleep(for: .seconds(1)) } }
        TileCache.io.async { TileCache.prune() }
        // Save before the lid closes so nothing since the last periodic save is lost.
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.saveTrail() }
        }
    }

    func pollGPS() async {
        guard let f = try? await Feed.fix() else { return }
        fix = f; lastOK = Date()
        maxSpeed = max(maxSpeed, f.speed)
        if f.speed > 5 { TileCache.prefetch(ahead: f) }
        let here = CLLocation(latitude: f.lat, longitude: f.lon)
        if tripStart == 0 { tripStart = Date().timeIntervalSince1970 }
        let t = Date().timeIntervalSince1970
        if let l = trail.last {
            let d = here.distance(from: CLLocation(latitude: l.latitude, longitude: l.longitude))
            if d < 15 { return }
            // Gaps (lid closed / Wi-Fi down) count as a straight line if the implied speed is train-like
            // (< 90 m/s ≈ 200 mph) and the gap is < 3 h (longer = probably a different trip). Else a GPS glitch.
            let gap = lastPointTime > 0 ? t - lastPointTime : 0
            if gap < 10_800, d < 90 * max(gap, 3) { tripDist += d }
        }
        lastPointTime = t
        trail.append(f.coord)
        if trail.count > 20_000 { trail.removeFirst(trail.count - 20_000) }
        unsaved += 1
        if unsaved >= 5 { saveTrail() }
    }

    func saveTrail() {
        unsaved = 0
        let ud = UserDefaults.standard
        ud.set(tripStart, forKey: "tripStart"); ud.set(tripDist, forKey: "tripDist")
        ud.set(maxSpeed, forKey: "maxSpeed"); ud.set(lastPointTime, forKey: "lastPointTime")
        if let d = try? JSONEncoder().encode(trail.map { [$0.latitude, $0.longitude] }) { try? d.write(to: trailURL) }
    }

    func clearTrail() { trail = []; tripStart = 0; tripDist = 0; maxSpeed = 0; lastPointTime = 0; saveTrail() }

    /// Saves the current trip (if it went anywhere) to the Trips list, then starts a fresh one.
    func endTrip() {
        if trail.count > 1, tripDist > 100 {
            let step = max(1, trail.count / 1_500)
            var pts = stride(from: 0, to: trail.count, by: step).map { [trail[$0].latitude, trail[$0].longitude] }
            if let l = trail.last, step > 1 { pts.append([l.latitude, l.longitude]) }
            let tn = train.map { "\($0.routeName ?? "Train") #\($0.trainNum ?? "?")" }
            trips.insert(SavedTrip(start: Date(timeIntervalSince1970: tripStart > 0 ? tripStart : Date().timeIntervalSince1970),
                                   end: Date(), distance: tripDist, maxSpeed: maxSpeed, train: tn,
                                   from: nearestStation(trail.first!), to: nearestStation(trail.last!), points: pts), at: 0)
            if trips.count > 100 { trips.removeLast(trips.count - 100) }
            saveTrips()
        }
        clearTrail()
    }

    func deleteTrip(_ t: SavedTrip) { trips.removeAll { $0.id == t.id }; if shownTrip?.id == t.id { shownTrip = nil }; saveTrips() }
    func saveTrips() { if let d = try? JSONEncoder().encode(trips) { try? d.write(to: tripsURL) } }

    func nearestStation(_ c: CLLocationCoordinate2D) -> String? {
        let p = CLLocation(latitude: c.latitude, longitude: c.longitude)
        let best = stations.values.min { p.distance(from: CLLocation(latitude: $0.lat, longitude: $0.lon)) < p.distance(from: CLLocation(latitude: $1.lat, longitude: $1.lon)) }
        guard let b = best, p.distance(from: CLLocation(latitude: b.lat, longitude: b.lon)) < 5_000 else { return nil }
        return b.name ?? b.code
    }

    /// Writes a GPX track to ~/Downloads and reveals it in Finder.
    func exportGPX(_ t: SavedTrip) {
        let pts = t.points.map { "<trkpt lat=\"\($0[0])\" lon=\"\($0[1])\"/>" }.joined(separator: "\n")
        let name = t.title.replacingOccurrences(of: "\"", with: "'")
        let gpx = """
        <?xml version="1.0" encoding="UTF-8"?>
        <gpx version="1.1" creator="TrainBar" xmlns="http://www.topografix.com/GPX/1/1">
        <metadata><name>\(name)</name><time>\(ISO8601DateFormatter().string(from: t.start))</time></metadata>
        <trk><name>\(name)</name><trkseg>
        \(pts)
        </trkseg></trk></gpx>
        """
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd-HHmm"
        let u = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask)[0].appendingPathComponent("TrainBar-\(f.string(from: t.start)).gpx")
        if (try? gpx.write(to: u, atomically: true, encoding: .utf8)) != nil { NSWorkspace.shared.activateFileViewerSelecting([u]) }
    }

    func pollAmtraker() async {
        if stations.isEmpty, let d = try? await Feed.data("https://api-v3.amtraker.com/v3/stations", timeout: 10),
           let s = try? JSONDecoder().decode(Lossy<Station>.self, from: d).dict, !s.isEmpty {
            stations = s
            if let e = try? JSONEncoder().encode(s) { try? e.write(to: stationsURL) }
        }
        guard let d = try? await Feed.data("https://api-v3.amtraker.com/v3/trains", timeout: 10),
              let all = try? JSONDecoder().decode(Lossy<[Train]>.self, from: d).dict else { return }
        let trains = all.values.flatMap { $0 }
        let want = trainNum.trimmingCharacters(in: .whitespaces)
        if !want.isEmpty {
            train = all[want]?.first ?? trains.first { $0.trainNum == want }
        } else if let f = fix {
            let me = CLLocation(latitude: f.lat, longitude: f.lon)
            let mph = f.speed * 2.23694
            // Amtraker positions lag minutes behind, so on busy corridors nearest-train is unreliable:
            // score distance + speed mismatch + direction mismatch, and stick with the current match.
            let compassDeg = ["N": 0.0, "NE": 45, "E": 90, "SE": 135, "S": 180, "SW": 225, "W": 270, "NW": 315]
            func score(_ t: Train) -> Double? {
                guard let la = t.lat?.v, let lo = t.lon?.v else { return nil }
                let dist = me.distance(from: CLLocation(latitude: la, longitude: lo))
                guard dist < 15_000 else { return nil }
                var sc = dist + 100 * abs((t.velocity?.v ?? mph) - mph)        // 1 mph ≈ 100 m
                if f.speed > 3, let h = t.heading.flatMap({ compassDeg[$0] }) {
                    let dh = abs((f.course - h + 540).truncatingRemainder(dividingBy: 360) - 180)
                    if dh > 60 { sc += 20_000 }                                  // going the other way
                }
                if t.trainID != nil, t.trainID == train?.trainID { sc -= 3_000 } // stickiness
                return sc
            }
            train = trains.compactMap { t in score(t).map { (t, $0) } }.min { $0.1 < $1.1 }?.0
        } else { train = nil }
    }

    /// Stations within 40 km, from the cached Amtraker list: map context that needs no tiles/internet.
    var nearbyStations: [Station] {
        guard let f = fix else { return [] }
        let me = CLLocation(latitude: f.lat, longitude: f.lon)
        return stations.values.map { ($0, me.distance(from: CLLocation(latitude: $0.lat, longitude: $0.lon))) }
            .filter { $0.1 < 40_000 }.sorted { $0.1 < $1.1 }.prefix(30).map { $0.0 }
    }

    var routeCoords: [CLLocationCoordinate2D] {
        (train?.stations ?? []).compactMap { $0.code.flatMap { stations[$0] } }.map { .init(latitude: $0.lat, longitude: $0.lon) }
    }

    var nextStop: (name: String, eta: Date?)? {
        guard let s = train?.stations?.first(where: { $0.status != "Departed" }) else { return nil }
        let iso = ISO8601DateFormatter(), isoF = ISO8601DateFormatter()
        isoF.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let str = s.arr ?? s.schArr
        return (s.name ?? s.code ?? "?", str.flatMap { iso.date(from: $0) ?? isoF.date(from: $0) })
    }
}

// MARK: - Formatting

func speedText(_ ms: Double, kmh: Bool) -> String {
    kmh ? "\(Int((ms * 3.6).rounded())) km/h" : "\(Int((ms * 2.23694).rounded())) mph"
}

func compass(_ deg: Double) -> String {
    ["N", "NE", "E", "SE", "S", "SW", "W", "NW"][Int(((deg.truncatingRemainder(dividingBy: 360) + 360) / 45).rounded()) % 8]
}

// MARK: - Views

struct MenuLabel: View {
    @ObservedObject var store: TrainStore
    @AppStorage("useKmh") var kmh = false
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "tram.fill")
            Text(store.online ? speedText(store.fix?.speed ?? 0, kmh: kmh) : "—")
        }
    }
}

struct Stat: View {
    let title: String, value: String
    var body: some View {
        VStack(spacing: 2) {
            Text(value).font(.system(.body, design: .rounded).weight(.semibold)).monospacedDigit()
            Text(title).font(.caption2).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity)
    }
}

struct ContentView: View {
    @ObservedObject var store: TrainStore
    @AppStorage("useKmh") var kmh = false

    var body: some View {
        VStack(spacing: 10) {
            Picker("", selection: $store.tab) { Text("Live").tag(0); Text("Trips (\(store.trips.count))").tag(1) }
                .pickerStyle(.segmented).labelsHidden()
            if store.tab == 1 { TripsView(store: store, kmh: kmh) } else {
            HStack(alignment: .firstTextBaseline) {
                Text(store.online ? String(Int(((store.fix?.speed ?? 0) * (kmh ? 3.6 : 2.23694)).rounded())) : "—")
                    .font(.system(size: 56, weight: .bold, design: .rounded)).monospacedDigit()
                Picker("", selection: $kmh) { Text("mph").tag(false); Text("km/h").tag(true) }
                    .pickerStyle(.segmented).labelsHidden().frame(width: 120)
                Spacer()
            }
            HStack {
                Stat(title: "heading", value: store.fix.map { compass($0.course) } ?? "—")
                Stat(title: "altitude", value: store.fix.map { "\(Int($0.alt)) m" } ?? "—")
                Stat(title: "GPS sats", value: store.fix.map { "\($0.sats)" } ?? "—")
                Stat(title: "max", value: speedText(store.maxSpeed, kmh: kmh))
            }
            HStack {
                Stat(title: "trip avg", value: store.tripAvg > 0 ? speedText(store.tripAvg, kmh: kmh) : "—")
                Stat(title: "distance", value: kmh ? String(format: "%.1f km", store.tripDist / 1000) : String(format: "%.1f mi", store.tripDist / 1609.34))
                Stat(title: "trip time", value: String(format: "%d:%02d", Int(store.tripTime) / 3600, Int(store.tripTime) % 3600 / 60))
            }
            trainCard
            MapView(store: store)
                .overlay(alignment: .bottomLeading) {
                    Text("© OpenStreetMap contributors").font(.system(size: 9)).foregroundStyle(.black)
                        .padding(.horizontal, 3).background(.white.opacity(0.75))
                }
                .overlay(alignment: .topLeading) {
                    if let t = store.shownTrip {
                        Button("Hide \(t.title) ✕") { store.shownTrip = nil }.controlSize(.small).padding(6)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }
            HStack(spacing: 8) {
                Text(store.lastOK.map { "\(Int(store.now.timeIntervalSince($0))) s ago" } ?? "No data").font(.caption)
                    .foregroundStyle(store.online ? Color.secondary : Color.red)
                Spacer()
                Toggle("Follow", isOn: $store.follow).toggleStyle(.checkbox).font(.caption)
                Menu("Cache \(store.cacheMB) MB") {
                    ForEach([50, 100, 250], id: \.self) { mb in
                        Button((TileCache.capMB == mb ? "✓ " : "") + "Limit \(mb) MB") {
                            UserDefaults.standard.set(mb, forKey: "tileCacheMB"); TileCache.io.async { TileCache.prune() }
                        }
                    }
                    Divider()
                    Button("Clear map cache") { TileCache.clear() }
                }.menuStyle(.borderlessButton).fixedSize()
                Button("End trip") { store.endTrip() }.help("Save this trip to Trips and start a new one")
                Button("Quit") { store.saveTrail(); NSApp.terminate(nil) }
            }.controlSize(.small)
        }
        .padding(12)
        .frame(width: 380, height: 630)
    }

    var trainCard: some View {
        VStack(alignment: .leading, spacing: 3) {
            if let t = store.train {
                Text("\(t.routeName ?? "Train") #\(t.trainNum ?? "?") → \(t.destName ?? "?")").font(.subheadline.bold())
                HStack {
                    if let n = store.nextStop {
                        Text("Next: \(n.name)" + (n.eta.map { " · " + $0.formatted(date: .omitted, time: .shortened) } ?? ""))
                    }
                    Spacer()
                    Text(t.trainTimely ?? "").foregroundStyle(t.trainTimely?.localizedCaseInsensitiveContains("late") == true ? .orange : .green)
                }.font(.caption)
            }
            HStack {
                Text("Train #").font(.caption).foregroundStyle(.secondary)
                TextField("auto", text: store.$trainNum).textFieldStyle(.roundedBorder).frame(width: 70).controlSize(.small)
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

}

struct TripsView: View {
    @ObservedObject var store: TrainStore
    let kmh: Bool
    var body: some View {
        if store.trips.isEmpty {
            VStack(spacing: 6) {
                Spacer()
                Image(systemName: "tram").font(.largeTitle).foregroundStyle(.secondary)
                Text("No saved trips yet").font(.headline)
                Text("Press End trip when you arrive to save the trip here.").font(.caption).foregroundStyle(.secondary)
                Spacer()
            }.frame(maxWidth: .infinity)
        } else {
            ScrollView {
                VStack(spacing: 8) { ForEach(store.trips) { row($0) } }
            }
        }
    }

    func row(_ t: SavedTrip) -> some View {
        let dist = kmh ? String(format: "%.0f km", t.distance / 1000) : String(format: "%.0f mi", t.distance / 1609.34)
        let dur = Int(t.end.timeIntervalSince(t.start))
        return VStack(alignment: .leading, spacing: 3) {
            Text(t.title).font(.subheadline.bold()).lineLimit(1)
            Text([t.train, t.start.formatted(date: .abbreviated, time: .shortened)].compactMap { $0 }.joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
            Text("\(dist) · \(dur / 3600)h \(dur % 3600 / 60)m · avg \(speedText(t.avg, kmh: kmh)) · max \(speedText(t.maxSpeed, kmh: kmh))")
                .font(.caption).monospacedDigit()
            HStack {
                Button("Show on map") { store.shownTrip = t; store.follow = false; store.tab = 0 }
                Button("Export GPX") { store.exportGPX(t) }
                Spacer()
                Button(role: .destructive) { store.deleteTrip(t) } label: { Image(systemName: "trash") }
            }.controlSize(.small)
        }
        .padding(8).frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.secondary.opacity(0.1)))
    }
}

// MARK: - Map (MKMapView: SwiftUI Map can't take a custom cached tile overlay)

/// Scroll (trackpad or wheel) zooms around the centre; drag still pans.
/// Zooming about the centre keeps Follow on.
final class ZoomMapView: MKMapView {
    override func scrollWheel(with e: NSEvent) {
        let dy = e.hasPreciseScrollingDeltas ? e.scrollingDeltaY : e.scrollingDeltaY * 8
        if dy != 0 { zoom(by: exp(-dy * 0.01)) }          // scroll up = zoom in
    }
    /// Region-change callbacks can't tell our own recentring from a user drag, so watch raw mouse drags
    /// over the map: a real drag is the only thing that turns Follow off.
    var onUserPan: (() -> Void)?
    private var monitor: Any?
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let m = monitor { NSEvent.removeMonitor(m); monitor = nil }
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDragged) { [weak self] e in
            if let self, e.window === self.window, self.bounds.contains(self.convert(e.locationInWindow, from: nil)) { self.onUserPan?() }
            return e
        }
    }
    func zoom(by f: Double) {
        var r = region
        let lat = min(max(r.span.latitudeDelta * f, 0.002), 40)   // clamp: invalid regions crash MapKit
        r.span = MKCoordinateSpan(latitudeDelta: lat, longitudeDelta: r.span.longitudeDelta * lat / r.span.latitudeDelta)
        setRegion(r, animated: false)
    }
}

struct MapView: NSViewRepresentable {
    @ObservedObject var store: TrainStore

    func makeCoordinator() -> Coordinator { Coordinator(store) }

    func makeNSView(context: Context) -> MKMapView {
        let m = ZoomMapView()
        m.delegate = context.coordinator
        let co = context.coordinator
        m.onUserPan = { [weak co] in co?.userPanned() }
        m.showsZoomControls = true; m.showsCompass = true; m.showsScale = true
        m.addOverlay(TileCache(), level: .aboveLabels)
        let c = store.fix?.coord ?? .init(latitude: 38.9, longitude: -77.03)
        context.coordinator.move(m, to: MKCoordinateRegion(center: c, latitudinalMeters: 20_000, longitudinalMeters: 20_000))
        return m
    }

    func updateNSView(_ m: MKMapView, context: Context) { context.coordinator.sync(m) }

    @MainActor final class Coordinator: NSObject, MKMapViewDelegate {
        let store: TrainStore
        let me = MKPointAnnotation()
        var trailLine: MKPolyline?, routeLine: MKPolyline?, savedLine: MKPolyline?, savedID: UUID?
        var trailCount = -1, routeKey = "", stationKey = ""
        var stationPins: [MKPointAnnotation] = []
        var wasFollowing = false

        init(_ s: TrainStore) { store = s }

        func move(_ m: MKMapView, to r: MKCoordinateRegion) { m.setRegion(r, animated: false) }
        func userPanned() { if store.follow { store.follow = false }; wasFollowing = false }

        /// Diff-updates overlays/annotations; recentres only on drift (each camera jump cancels tile loads).
        func sync(_ m: MKMapView) {
            if store.trail.count != trailCount {
                trailCount = store.trail.count
                if let l = trailLine { m.removeOverlay(l) }
                trailLine = store.trail.count > 1 ? MKPolyline(coordinates: store.trail, count: store.trail.count) : nil
                if let l = trailLine { l.title = "trail"; m.addOverlay(l, level: .aboveLabels) }
            }
            let rc = store.routeCoords, rk = "\(store.train?.trainID ?? "")/\(rc.count)"
            if rk != routeKey {
                routeKey = rk
                if let l = routeLine { m.removeOverlay(l) }
                routeLine = rc.count > 1 ? MKPolyline(coordinates: rc, count: rc.count) : nil
                if let l = routeLine { l.title = "route"; m.insertOverlay(l, above: m.overlays.first { $0 is TileCache }!) }
            }
            let st = store.nearbyStations, sk = st.map { $0.code ?? "" }.joined(separator: ",")
            if sk != stationKey {
                stationKey = sk
                m.removeAnnotations(stationPins)
                stationPins = st.map { s in let a = MKPointAnnotation(); a.coordinate = .init(latitude: s.lat, longitude: s.lon); a.title = s.name ?? s.code; return a }
                m.addAnnotations(stationPins)
            }
            if store.shownTrip?.id != savedID {
                savedID = store.shownTrip?.id
                if let l = savedLine { m.removeOverlay(l); savedLine = nil }
                if let t = store.shownTrip, t.points.count > 1 {
                    let c = t.points.map { CLLocationCoordinate2D(latitude: $0[0], longitude: $0[1]) }
                    let l = MKPolyline(coordinates: c, count: c.count); l.title = "saved"
                    m.addOverlay(l, level: .aboveLabels); savedLine = l
                    m.setVisibleMapRect(l.boundingMapRect, edgePadding: NSEdgeInsets(top: 30, left: 20, bottom: 20, right: 20), animated: false)
                }
            }
            guard let f = store.fix else { return }
            me.coordinate = f.coord
            if m.annotations.first(where: { $0 === me }) == nil { m.addAnnotation(me) }
            (m.view(for: me)?.subviews.first as? NSImageView)?.frameCenterRotation = -f.course
            if store.follow {
                let spanM = m.region.span.latitudeDelta * 111_000
                let off = CLLocation(latitude: m.centerCoordinate.latitude, longitude: m.centerCoordinate.longitude)
                    .distance(from: CLLocation(latitude: f.lat, longitude: f.lon))
                // Glide to the train on (nearly) every fix; tiles are disk-cached so recentring is cheap now.
                if !wasFollowing { move(m, to: MKCoordinateRegion(center: f.coord, span: m.region.span)) }
                else if off > spanM * 0.02 { m.setCenter(f.coord, animated: true) }
            }
            wasFollowing = store.follow
        }

        func mapView(_ m: MKMapView, rendererFor o: MKOverlay) -> MKOverlayRenderer {
            if let t = o as? MKTileOverlay { return MKTileOverlayRenderer(tileOverlay: t) }
            guard let p = o as? MKPolyline else { return MKOverlayRenderer(overlay: o) }
            let r = MKPolylineRenderer(polyline: p)
            if p.title == "saved" { r.strokeColor = .systemPurple; r.lineWidth = 4; return r }
            if p.title == "route" { r.strokeColor = .systemGray; r.lineWidth = 3; r.lineDashPattern = [6, 4] }
            else { r.strokeColor = .systemBlue; r.lineWidth = 4 }
            return r
        }

        func mapView(_ m: MKMapView, viewFor a: MKAnnotation) -> MKAnnotationView? {
            if a === me {
                let v = MKAnnotationView(annotation: a, reuseIdentifier: "me")
                v.frame = NSRect(x: 0, y: 0, width: 26, height: 26)
                let iv = NSImageView(frame: v.bounds)
                iv.image = NSImage(systemSymbolName: "location.north.fill", accessibilityDescription: "train")?
                    .withSymbolConfiguration(.init(pointSize: 20, weight: .bold).applying(.init(paletteColors: [.systemRed])))
                iv.frameCenterRotation = -(store.fix?.course ?? 0)
                v.addSubview(iv); v.displayPriority = .required; v.zPriority = .max
                return v
            }
            let v = (m.dequeueReusableAnnotationView(withIdentifier: "st") as? MKMarkerAnnotationView)
                ?? MKMarkerAnnotationView(annotation: a, reuseIdentifier: "st")
            v.annotation = a; v.markerTintColor = .systemGray; v.glyphImage = NSImage(systemSymbolName: "tram.fill", accessibilityDescription: nil)
            v.titleVisibility = .visible; v.displayPriority = .defaultLow
            return v
        }
    }
}

// MARK: - App

@main
struct TrainBarApp: App {
    @StateObject var store = TrainStore()
    init() { NSApplication.shared.setActivationPolicy(.accessory) }
    var body: some Scene {
        MenuBarExtra { ContentView(store: store) } label: { MenuLabel(store: store) }
            .menuBarExtraStyle(.window)
    }
}
