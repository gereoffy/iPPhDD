import AppKit
import Foundation
import ImageIO

/// Egy fotó vagy videó a telefonon (a Photos.sqlite ZASSET táblájának egy sora).
struct PhotoAsset: Identifiable, Hashable, Sendable, Codable {
    let id: Int64            // Z_PK
    let uuid: String
    let directory: String    // pl. "DCIM/245APPLE"
    let filename: String     // pl. "IMG_5188.JPG"
    let date: Date
    var isFavorite: Bool
    let latitude: Double?
    let longitude: Double?
    let isVideo: Bool
    let isLive: Bool
    var isEdited: Bool
    let isScreenshot: Bool
    let duration: Double
    var fileSize: Int64

    var baseName: String { (filename as NSString).deletingPathExtension }
    var remotePath: String { "/" + directory + "/" + filename }
    var folderName: String { (directory as NSString).lastPathComponent }
    var hasLocation: Bool { latitude != nil && longitude != nil }
    /// Ezzel a kulccsal párosítjuk a PTP (Image Capture) elemekhez: "245APPLE/IMG_5188".
    var groupKey: String { PhotoAsset.groupKey(folder: folderName, filename: filename) }

    static func groupKey(folder: String, filename: String) -> String {
        folder.uppercased() + "/" + normalizedBase(filename)
    }

    /// Fájlnév kiterjesztés nélkül, nagybetűvel; IMG_E1234 (szerkesztett) és IMG_O1234 → IMG_1234.
    static func normalizedBase(_ filename: String) -> String {
        var base = (filename as NSString).deletingPathExtension.uppercased()
        if base.hasPrefix("IMG_E") || base.hasPrefix("IMG_O") {
            let rest = base.dropFirst(5)
            if !rest.isEmpty, rest.allSatisfy(\.isNumber) { base = "IMG_" + rest }
        }
        return base
    }

    var editedBaseName: String {
        baseName.uppercased().hasPrefix("IMG_") ? "IMG_E" + baseName.dropFirst(4) : baseName + "_E"
    }
}

/// A fotólista helyi gyorsítótára (telefononként), hogy indításkor ne kelljen mindent újraolvasni.
struct AssetCache: Codable {
    static let currentVersion = 1
    var version = AssetCache.currentVersion
    var udid: String
    var maxPK: Int64
    var fullSyncAt: Date
    var assets: [PhotoAsset]

    static func url(udid: String) -> URL {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("iPhoneFotok", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("lista-\(udid).json")
    }

    static func load(udid: String) -> AssetCache? {
        guard let d = try? Data(contentsOf: url(udid: udid)),
              let c = try? JSONDecoder().decode(AssetCache.self, from: d),
              c.version == currentVersion, c.udid == udid else { return nil }
        return c
    }

    func save() {
        if let d = try? JSONEncoder().encode(self) { try? d.write(to: AssetCache.url(udid: udid), options: .atomic) }
    }
}

/// Kapcsolat a telefonnal AFC-n keresztül. Három külön AFC-csatornát használ: egyet az
/// adatbázishoz és a letöltésekhez, egyet a bélyegképekhez (hogy a görgetés letöltés közben
/// is gyors maradjon), és egyet a háttérben futó fájlméret-gyűjtéshez.
final class PhoneConnection: @unchecked Sendable {
    let udid: String
    let name: String
    let main: MobileDeviceAFC
    let thumbs: MobileDeviceAFC
    let meta: MobileDeviceAFC
    let queue = DispatchQueue(label: "iphonefotok.afc.main", qos: .userInitiated)
    let thumbQueue = DispatchQueue(label: "iphonefotok.afc.thumb", qos: .userInitiated)
    let metaQueue = DispatchQueue(label: "iphonefotok.afc.meta", qos: .utility)

    private init(udid: String, name: String, main: MobileDeviceAFC, thumbs: MobileDeviceAFC, meta: MobileDeviceAFC) {
        self.udid = udid; self.name = name; self.main = main; self.thumbs = thumbs; self.meta = meta
    }

    /// Kapcsolódás az első USB-n csatlakoztatott iPhone-hoz. Blokkol, háttérszálon hívandó.
    static func connect() throws -> PhoneConnection {
        let m = try MobileDeviceAFC()
        let udid = try m.connect(udid: nil)
        let t = try MobileDeviceAFC()
        _ = try t.connect(udid: udid)
        let x = try MobileDeviceAFC()
        _ = try x.connect(udid: udid)
        return PhoneConnection(udid: udid, name: m.deviceName ?? "iPhone", main: m, thumbs: t, meta: x)
    }

    func close() {
        queue.sync { main.close() }
        thumbQueue.sync { thumbs.close() }
        metaQueue.sync { meta.close() }
    }

    /// Futtatás a fő AFC-sorban, async formában.
    func run<T>(_ work: @escaping (MobileDeviceAFC) throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { cont in
            queue.async { cont.resume(with: Result { try work(self.main) }) }
        }
    }

    // MARK: - Fotólista betöltése

    struct LoadResult {
        var assets: [PhotoAsset]
        var maxPK: Int64
        var skippedNotInDCIM: Int
        var added = 0
        var removed = 0
    }

    private struct Schema {
        let table: String
        let cols: Set<String>
        func col(_ name: String) -> String { cols.contains(name) ? name : "NULL AS \(name)" }
        var notTrashed: String { cols.contains("ZTRASHEDSTATE") ? "ZTRASHEDSTATE = 0" : "1" }
        var selectList: String {
            "Z_PK, \(col("ZUUID")), \(col("ZDIRECTORY")), \(col("ZFILENAME")), \(col("ZDATECREATED")), "
            + "\(col("ZFAVORITE")), \(col("ZLATITUDE")), \(col("ZLONGITUDE")), \(col("ZKIND")), "
            + "\(col("ZKINDSUBTYPE")), \(col("ZDURATION")), \(col("ZADJUSTMENTTIMESTAMP"))"
        }
    }

    private func schema(_ db: RemotePhotosDB) -> Schema {
        let table = db.columns(of: "ZASSET").isEmpty ? "ZGENERICASSET" : "ZASSET"
        return Schema(table: table, cols: db.columns(of: table))
    }

    /// Sorok beolvasása; a nem DCIM-beli (pl. csak felhőben lévő) elemeket kihagyja.
    private func readAssets(_ db: RemotePhotosDB, _ s: Schema, where cond: String,
                            into assets: inout [PhotoAsset], maxPK: inout Int64) throws -> Int {
        var skipped = 0
        let sql = "SELECT \(s.selectList) FROM \(s.table) WHERE \(s.notTrashed) AND (\(cond))"
        try db.query(sql) { r in
            guard case .int(let pk)? = r["Z_PK"] else { skipped += 1; return }
            maxPK = max(maxPK, pk)
            guard case .text(let dir)? = r["ZDIRECTORY"], case .text(let file)? = r["ZFILENAME"],
                  dir.hasPrefix("DCIM/") else { skipped += 1; return }
            func d(_ k: String) -> Double? {
                switch r[k] { case .double(let v)?: return v; case .int(let v)?: return Double(v); default: return nil }
            }
            func i(_ k: String) -> Int64 { if case .int(let v)? = r[k] { return v }; return Int64(d(k) ?? 0) }
            var lat = d("ZLATITUDE"), lon = d("ZLONGITUDE")
            if let la = lat, let lo = lon, la <= -180 || lo <= -180 || (la == 0 && lo == 0) { lat = nil; lon = nil }
            let uuid: String = { if case .text(let u)? = r["ZUUID"] { return u }; return "pk-\(pk)" }()
            let edited: Bool = { if case .null? = r["ZADJUSTMENTTIMESTAMP"] { return false }; return r["ZADJUSTMENTTIMESTAMP"] != nil }()
            let kind = i("ZKIND"), sub = i("ZKINDSUBTYPE")
            assets.append(PhotoAsset(
                id: pk, uuid: uuid, directory: dir, filename: file,
                date: Date(timeIntervalSinceReferenceDate: d("ZDATECREATED") ?? 0),
                isFavorite: i("ZFAVORITE") != 0, latitude: lat, longitude: lon,
                isVideo: kind == 1, isLive: kind == 0 && sub == 2, isEdited: edited,
                isScreenshot: kind == 0 && sub == 10, duration: d("ZDURATION") ?? 0, fileSize: 0))
        }
        return skipped
    }

    private func pkSet(_ db: RemotePhotosDB, _ sql: String) throws -> Set<Int64> {
        var out = Set<Int64>()
        try db.query(sql) { r in if case .int(let v)? = r["Z_PK"] { out.insert(v) } }
        return out
    }

    /// Teljes beolvasás (kb. 15-20 mp 90 ezer elemnél). A fő sorban fut (blokkol).
    /// A `previous` lista fájlméreteit átveszi a változatlan elemekhez.
    func fullScan(workDir: URL, previous: [PhotoAsset], progress: @escaping (Int64) -> Void) throws -> LoadResult {
        let db = try RemotePhotosDB(afc: main, workDir: workDir)
        defer { db.close() }
        db.reader.onFetch = progress
        let s = schema(db)
        var assets: [PhotoAsset] = []
        assets.reserveCapacity(previous.count + 1000)
        var maxPK: Int64 = 0
        let skipped = try readAssets(db, s, where: "1", into: &assets, maxPK: &maxPK)
        let oldSizes = Dictionary(previous.map { ($0.uuid, $0.fileSize) }, uniquingKeysWith: { a, _ in a })
        for i in assets.indices { assets[i].fileSize = oldSizes[assets[i].uuid] ?? 0 }
        assets.sort { $0.date > $1.date }
        let oldIDs = Set(previous.map(\.uuid)), newIDs = Set(assets.map(\.uuid))
        return LoadResult(assets: assets, maxPK: maxPK, skippedNotInDCIM: skipped,
                          added: newIDs.subtracting(oldIDs).count, removed: oldIDs.subtracting(newIDs).count)
    }

    /// Gyors szinkron a gyorsítótárhoz képest (kb. 1-2 mp): új elemek, törölt elemek,
    /// kedvenc- és szerkesztés-változások az adatbázis indexeiből.
    func quickSync(cache: AssetCache, workDir: URL) throws -> LoadResult {
        let db = try RemotePhotosDB(afc: main, workDir: workDir)
        defer { db.close() }
        let s = schema(db)
        var maxPK = cache.maxPK
        var fresh: [PhotoAsset] = []
        let skipped = try readAssets(db, s, where: "Z_PK > \(cache.maxPK)", into: &fresh, maxPK: &maxPK)
        let alive = try pkSet(db, "SELECT Z_PK FROM \(s.table) WHERE \(s.notTrashed)")
        let favs = s.cols.contains("ZFAVORITE")
            ? try pkSet(db, "SELECT Z_PK FROM \(s.table) WHERE ZFAVORITE = 1 AND \(s.notTrashed)") : []
        let edited = s.cols.contains("ZADJUSTMENTTIMESTAMP")
            ? try pkSet(db, "SELECT Z_PK FROM \(s.table) WHERE ZADJUSTMENTTIMESTAMP IS NOT NULL") : []

        var assets: [PhotoAsset] = []
        assets.reserveCapacity(cache.assets.count + fresh.count)
        var removed = 0
        for var a in cache.assets {
            guard alive.contains(a.id) else { removed += 1; continue }
            a.isFavorite = favs.contains(a.id)
            a.isEdited = edited.contains(a.id)
            assets.append(a)
        }
        let known = Set(assets.map(\.id))
        let added = fresh.filter { !known.contains($0.id) }
        assets.append(contentsOf: added)
        assets.sort { $0.date > $1.date }
        return LoadResult(assets: assets, maxPK: maxPK, skippedNotInDCIM: skipped, added: added.count, removed: removed)
    }

    /// A telefonon éppen kedvencként jelölt fotók azonosítói (Z_PK), közvetlenül törlés előtt, frissen.
    /// (A kedvencek indexéből olvas, ezért ~0,2 mp.)
    func currentFavoritePKs(workDir: URL) throws -> Set<Int64> {
        let db = try RemotePhotosDB(afc: main, workDir: workDir)
        defer { db.close() }
        let s = schema(db)
        guard s.cols.contains("ZFAVORITE") else { return [] }
        return try pkSet(db, "SELECT Z_PK FROM \(s.table) WHERE ZFAVORITE = 1 AND \(s.notTrashed)")
    }

    /// Fájlméretek lekérdezése a háttérben (elemenként kb. 1 ms). A `batch` blokk
    /// időnként megkapja az addig összegyűjtött méreteket. Megszakítható a `shouldStop`-pal.
    func fetchSizes(for items: [(id: Int64, path: String)], shouldStop: @escaping () -> Bool,
                    batch: @escaping (_ sizes: [Int64: Int64], _ processed: Int, _ finished: Bool) -> Void) {
        metaQueue.async { [self] in
            var acc: [Int64: Int64] = [:]
            var processed = 0
            for it in items {
                if shouldStop() { break }
                if let s = meta.fileSize(it.path) { acc[it.id] = s }
                processed += 1
                if processed % 2000 == 0 { batch(acc, processed, false); acc = [:] }
            }
            batch(acc, processed, true)
        }
    }
}

/// Bélyegképek betöltése a telefonról (a Photos saját, előre elkészített 5005.JPG képei).
/// A legutóbb kért képet tölti be először, a görgetéssel eltűnt cellák kéréseit elhagyja,
/// üresjáratban pedig előre betölti a környező képeket a görgetés irányában.
final class ThumbnailLoader: @unchecked Sendable {
    private struct Pending {
        let id: Int64
        let token: UUID
        let path: String
        let cont: CheckedContinuation<NSImage?, Never>
    }

    static let maxPixel = 400

    private let lock = NSLock()
    private var stack: [Pending] = []
    private var running = false
    private let cache = NSCache<NSNumber, NSImage>()
    private var connection: PhoneConnection?
    // Előtöltés
    private var order: [PhotoAsset] = []
    private var orderIndex: [Int64: Int] = [:]
    private var anchor = 0
    private var direction = 1
    private var prefetchStep = 0
    private let prefetchAhead = 400
    private let prefetchBehind = 100

    init() {
        let ram = ProcessInfo.processInfo.physicalMemory
        cache.countLimit = 120_000
        cache.totalCostLimit = Int(min(ram / 6, 24 << 30))   // a RAM legfeljebb hatoda
    }

    func setConnection(_ c: PhoneConnection?) {
        lock.lock(); connection = c; lock.unlock()
        cache.removeAllObjects()
    }

    /// A rács aktuális sorrendje (szűrés után), az előtöltéshez.
    func setOrder(_ list: [PhotoAsset]) {
        let idx = Dictionary(uniqueKeysWithValues: list.enumerated().map { ($1.id, $0) })
        lock.lock(); order = list; orderIndex = idx; prefetchStep = 0; lock.unlock()
    }

    func cached(_ id: Int64) -> NSImage? { cache.object(forKey: NSNumber(value: id)) }

    private static func path(_ a: PhotoAsset) -> String {
        "/PhotoData/Thumbnails/V2/\(a.directory)/\(a.filename)/5005.JPG"
    }

    func image(for asset: PhotoAsset) async -> NSImage? {
        if let img = cached(asset.id) { return img }
        let token = UUID()
        let path = Self.path(asset)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (cont: CheckedContinuation<NSImage?, Never>) in
                lock.lock()
                stack.append(Pending(id: asset.id, token: token, path: path, cont: cont))
                if let i = orderIndex[asset.id] {
                    // Irány: csak nagyobb ugrásnál váltunk (egy soron belüli sorrend zajos).
                    if i > anchor + 12 { direction = 1 } else if i < anchor - 12 { direction = -1 }
                    anchor = i
                    prefetchStep = 0
                }
                let start = !running
                running = true
                lock.unlock()
                if start { pump() }
            }
        } onCancel: {
            lock.lock()
            if let i = stack.firstIndex(where: { $0.token == token }) {
                let p = stack.remove(at: i)
                lock.unlock()
                p.cont.resume(returning: nil)
            } else {
                lock.unlock()
            }
        }
    }

    /// A következő előtöltendő elem (zárolás alatt hívandó).
    private func nextPrefetch() -> PhotoAsset? {
        let total = prefetchAhead + prefetchBehind
        while prefetchStep < total {
            let k = prefetchStep
            prefetchStep += 1
            // először a görgetés irányában előre, aztán visszafelé
            let off = k < prefetchAhead ? (k + 1) * direction : -(k - prefetchAhead + 1) * direction
            let i = anchor + off
            guard i >= 0, i < order.count else { continue }
            let a = order[i]
            if cache.object(forKey: NSNumber(value: a.id)) == nil { return a }
        }
        return nil
    }

    private func load(_ path: String, id: Int64, conn: PhoneConnection) -> NSImage? {
        guard let data = conn.thumbs.readWholeFile(path), let img = Self.decode(data, maxPixel: Self.maxPixel) else { return nil }
        cache.setObject(img, forKey: NSNumber(value: id), cost: Int(img.size.width * img.size.height * 4))
        return img
    }

    private func pump() {
        lock.lock(); let conn = connection; lock.unlock()
        guard let conn else {
            lock.lock(); let all = stack; stack = []; running = false; lock.unlock()
            all.forEach { $0.cont.resume(returning: nil) }
            return
        }
        conn.thumbQueue.async { [self] in
            while true {
                lock.lock()
                if let p = stack.popLast() {
                    lock.unlock()
                    let img = cached(p.id) ?? load(p.path, id: p.id, conn: conn)
                    p.cont.resume(returning: img)
                    continue
                }
                guard connection === conn, let a = nextPrefetch() else { running = false; lock.unlock(); return }
                lock.unlock()
                _ = load(Self.path(a), id: a.id, conn: conn)
            }
        }
    }

    static func decode(_ data: Data, maxPixel: Int) -> NSImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixel,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }
}
