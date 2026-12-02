import AppKit
import Foundation
import Observation

struct MonthSection: Identifiable {
    let id: String          // "2024-05"
    let title: String       // "2024. május"
    let items: [PhotoAsset]
}

enum AssetFilter: String, CaseIterable, Identifiable {
    case all, favorites, photos, videos, notDownloaded, downloaded
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "Mind"
        case .favorites: return "Kedvencek"
        case .photos: return "Fotók"
        case .videos: return "Videók"
        case .notDownloaded: return "Nincs letöltve"
        case .downloaded: return "Letöltve"
        }
    }
}

/// Szálbiztos leállítás-jelző háttérfeladatokhoz.
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    var isStopped: Bool { lock.lock(); defer { lock.unlock() }; return stopped }
    func stop() { lock.lock(); stopped = true; lock.unlock() }
}

struct Operation {
    var title: String
    var detail: String = ""
    /// Sebesség és hátralévő idő (pl. „28 MB/s · kb. 6 perc van hátra”); üres, amíg nincs elég adat.
    var eta: String = ""
    var fraction: Double = 0
    var cancelled = false
}

@MainActor
@Observable
final class AppModel {
    enum Phase: Equatable { case disconnected, connecting, loading(String), ready, failed(String) }

    var phase: Phase = .disconnected
    var deviceName = ""
    private(set) var assets: [PhotoAsset] = []
    private(set) var sections: [MonthSection] = []
    private(set) var sectionsVersion = 0
    private var sectionIndex: [String: Int] = [:]
    /// A rács görgetése egy adott hónap elejére (a CollectionGrid állítja be).
    @ObservationIgnored var scrollToSection: ((Int) -> Void)?
    /// Évváltás után ide kell görgetni, amint a rács újratöltött.
    @ObservationIgnored var pendingScrollSection: Int?
    private(set) var visible: [PhotoAsset] = []
    private var visibleIndex: [Int64: Int] = [:]
    var filter: AssetFilter = .all { didSet { rebuild() } }
    /// Évszűrő (nil = minden év).
    var yearFilter: Int? { didSet { rebuild() } }
    /// Az évek listája darabszámmal, csökkenő sorrendben (az évválasztóhoz).
    private(set) var years: [(year: Int, count: Int)] = []
    var selection: Set<Int64> = []
    private var anchor: Int64?
    private(set) var downloaded: Set<String> = []
    var thumbSize: Double = UserDefaults.standard.object(forKey: "thumbSize") as? Double ?? 130 {
        didSet { UserDefaults.standard.set(thumbSize, forKey: "thumbSize") }
    }
    /// true: a teljes kép látszik (kicsinyítve, kerettel); false: négyzetre vágva kitölti a cellát.
    var thumbFit: Bool = UserDefaults.standard.bool(forKey: "thumbFit") {
        didSet { UserDefaults.standard.set(thumbFit, forKey: "thumbFit") }
    }
    var settings = DownloadSettings.load() { didSet { settings.save() } }
    var operation: Operation?
    var log: [String] = []
    var alert: (title: String, message: String)?
    var ptpState: PTPCatalog.State = .idle

    let thumbnails = ThumbnailLoader()
    private var connection: PhoneConnection?
    private var manifest: Manifest?
    private let ptp = PTPCatalog()
    private let workDir = FileManager.default.temporaryDirectory.appendingPathComponent("iPhoneFotok-db", isDirectory: true)

    init() {
        ptp.onChange = { [weak self] in
            guard let self else { return }
            self.ptpState = self.ptp.state
        }
        ptp.onLog = { [weak self] in self?.addLog($0) }
    }

    // MARK: - Statisztika

    var favoriteCount: Int { assets.lazy.filter(\.isFavorite).count }
    var selectedAssets: [PhotoAsset] { assets.filter { selection.contains($0.id) } }
    var selectedBytes: Int64 { assets.reduce(0) { selection.contains($1.id) ? $0 + $1.fileSize : $0 } }
    func isDownloaded(_ a: PhotoAsset) -> Bool { downloaded.contains(a.uuid) }

    func addLog(_ s: String) {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"
        let line = "\(f.string(from: Date()))  \(s)"
        log.append(line)
        if log.count > 5000 { log.removeFirst(log.count - 5000) }
        Self.appendToLogFile(line)
    }

    /// A napló a ~/Library/Logs/iPhoneFotok.log fájlba is íródik.
    nonisolated static func appendToLogFile(_ line: String) {
        let url = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Logs/iPhoneFotok.log")
        let data = Data((line + "\n").utf8)
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile(); h.write(data); try? h.close()
        } else {
            try? data.write(to: url)
        }
    }

    // MARK: - Kapcsolódás és betöltés

    /// Háttérben futó szinkronizálás állapota (az alsó sávban jelenik meg).
    var syncStatus: String?
    private(set) var lastFullSync: Date?
    private var maxPK: Int64 = 0
    private var sizeFillGeneration = 0
    private var sizeFillStop = StopFlag()

    func connect() {
        if case .connecting = phase { return }
        if case .loading = phase { return }
        phase = .connecting
        disconnectQuietly()
        Task.detached(priority: .userInitiated) {
            do {
                let conn = try PhoneConnection.connect()
                let cache = AssetCache.load(udid: conn.udid)
                await MainActor.run {
                    self.connection = conn
                    self.deviceName = conn.name
                    self.manifest = Manifest(udid: conn.udid)
                    self.downloaded = self.manifest?.downloadedUUIDs ?? []
                    self.thumbnails.setConnection(conn)
                    self.addLog("Kapcsolódva: \(conn.name)")
                    if let cache {
                        // Azonnal megjelenítjük a tárolt listát, és a háttérben frissítjük.
                        self.assets = cache.assets
                        self.maxPK = cache.maxPK
                        self.lastFullSync = cache.fullSyncAt
                        self.selection = []
                        self.rebuild()
                        self.phase = .ready
                        self.quickSync()
                    } else {
                        self.fullSync(initial: true)
                    }
                }
            } catch {
                await MainActor.run {
                    self.phase = .failed("\(error)")
                    self.addLog("Hiba: \(error)")
                }
            }
        }
    }

    /// Gyors frissítés: új, törölt, kedvenc- és szerkesztés-változások (1-2 mp).
    func quickSync() {
        guard let conn = connection, syncStatus == nil else { return }
        let cache = AssetCache(udid: conn.udid, maxPK: maxPK, fullSyncAt: lastFullSync ?? .distantPast, assets: assets)
        let workDir = self.workDir
        syncStatus = "Frissítés a telefonról…"
        Task.detached(priority: .userInitiated) {
            do {
                let started = Date()
                let r: PhoneConnection.LoadResult = try await conn.run { _ in try conn.quickSync(cache: cache, workDir: workDir) }
                await MainActor.run {
                    self.apply(r, full: false)
                    self.addLog(String(format: "Gyors frissítés: %d új, %d eltűnt elem (%.1f mp).", r.added, r.removed, Date().timeIntervalSince(started)))
                }
            } catch {
                await MainActor.run {
                    self.syncStatus = nil
                    self.addLog("Frissítési hiba: \(error)")
                }
            }
        }
    }

    /// Teljes szinkronizálás: a teljes lista újraolvasása a telefon adatbázisából.
    func fullSync(initial: Bool = false) {
        guard let conn = connection, syncStatus == nil else { return }
        let previous = assets
        let workDir = self.workDir
        if initial { phase = .loading("Fotólista beolvasása a telefonról…") }
        syncStatus = "Teljes szinkronizálás…"
        Task.detached(priority: .userInitiated) {
            do {
                let started = Date()
                let r: PhoneConnection.LoadResult = try await conn.run { _ in
                    try conn.fullScan(workDir: workDir, previous: previous) { bytes in
                        Task { @MainActor in
                            let msg = "Fotólista beolvasása a telefonról… \(bytes >> 20) MB"
                            if case .loading = self.phase { self.phase = .loading(msg) }
                            self.syncStatus = "Teljes szinkronizálás… \(bytes >> 20) MB"
                        }
                    }
                }
                await MainActor.run {
                    self.lastFullSync = Date()
                    self.apply(r, full: true)
                    self.addLog(String(format: "Teljes szinkronizálás: %d elem, %d kedvenc (%.0f mp).",
                                       r.assets.count, self.favoriteCount, Date().timeIntervalSince(started)))
                    if r.skippedNotInDCIM > 0 {
                        self.addLog("\(r.skippedNotInDCIM) elem nem a telefon DCIM mappájában van (pl. csak iCloudban) – ezek nem jelennek meg.")
                    }
                }
            } catch {
                await MainActor.run {
                    self.syncStatus = nil
                    if case .loading = self.phase { self.phase = .failed("\(error)") }
                    self.addLog("Szinkronizálási hiba: \(error)")
                }
            }
        }
    }

    private func apply(_ r: PhoneConnection.LoadResult, full: Bool) {
        let alive = Set(r.assets.map(\.id))
        assets = r.assets
        maxPK = r.maxPK
        selection = selection.intersection(alive)
        rebuild()
        phase = .ready
        syncStatus = nil
        saveCache()
        startSizeFill()
        if case .idle = ptp.state, let conn = connection {
            ptp.preferredSerial = conn.udid
            ptp.start()
        }
    }

    private func saveCache() {
        guard let conn = connection else { return }
        let c = AssetCache(udid: conn.udid, maxPK: maxPK, fullSyncAt: lastFullSync ?? .distantPast, assets: assets)
        DispatchQueue.global(qos: .utility).async { c.save() }
    }

    /// A még ismeretlen fájlméretek összegyűjtése a háttérben (első alkalommal pár perc).
    private func startSizeFill() {
        guard let conn = connection else { return }
        let missing = assets.filter { $0.fileSize == 0 }.map { (id: $0.id, path: $0.remotePath) }
        guard !missing.isEmpty else { return }
        sizeFillStop.stop()
        let stop = StopFlag()
        sizeFillStop = stop
        sizeFillGeneration += 1
        let gen = sizeFillGeneration
        let total = missing.count
        conn.fetchSizes(for: missing, shouldStop: { stop.isStopped }, batch: { [weak self] sizes, processed, finished in
            DispatchQueue.main.async {
                guard let self, self.sizeFillGeneration == gen else { return }
                if !sizes.isEmpty {
                    for i in self.assets.indices { if let s = sizes[self.assets[i].id] { self.assets[i].fileSize = s } }
                }
                if finished {
                    self.sizeStatus = nil
                    self.saveCache()
                } else {
                    self.sizeStatus = "Fájlméretek gyűjtése: \(processed) / \(total)"
                }
            }
        })
        sizeStatus = "Fájlméretek gyűjtése: 0 / \(total)"
    }

    var sizeStatus: String?

    private func disconnectQuietly() {
        sizeFillStop.stop()
        sizeFillGeneration += 1
        thumbnails.setConnection(nil)
        if let c = connection { DispatchQueue.global().async { c.close() } }
        connection = nil
    }

    // MARK: - Szűrés, csoportosítás

    private static let monthFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "hu_HU")
        f.dateFormat = "yyyy. LLLL"
        return f
    }()

    func rebuild() {
        let dl = downloaded
        let cal = Calendar.current
        var yc: [Int: Int] = [:]
        for a in assets { yc[cal.component(.year, from: a.date), default: 0] += 1 }
        years = yc.sorted { $0.key > $1.key }.map { (year: $0.key, count: $0.value) }
        var list: [PhotoAsset]
        switch filter {
        case .all: list = assets
        case .favorites: list = assets.filter(\.isFavorite)
        case .photos: list = assets.filter { !$0.isVideo }
        case .videos: list = assets.filter(\.isVideo)
        case .notDownloaded: list = assets.filter { !dl.contains($0.uuid) }
        case .downloaded: list = assets.filter { dl.contains($0.uuid) }
        }
        if let y = yearFilter { list = list.filter { cal.component(.year, from: $0.date) == y } }
        visible = list
        visibleIndex = Dictionary(uniqueKeysWithValues: list.enumerated().map { ($1.id, $0) })
        thumbnails.setOrder(list)
        var out: [MonthSection] = []
        var cur: [PhotoAsset] = []
        var curKey = ""
        for a in list {
            let c = cal.dateComponents([.year, .month], from: a.date)
            let key = String(format: "%04d-%02d", c.year ?? 0, c.month ?? 0)
            if key != curKey, !cur.isEmpty {
                out.append(MonthSection(id: curKey, title: Self.monthFormatter.string(from: cur[0].date), items: cur))
                cur = []
            }
            curKey = key
            cur.append(a)
        }
        if !cur.isEmpty { out.append(MonthSection(id: curKey, title: Self.monthFormatter.string(from: cur[0].date), items: cur)) }
        sections = out
        sectionIndex = Dictionary(uniqueKeysWithValues: out.enumerated().map { ($1.id, $0) })
        sectionsVersion += 1
    }

    // MARK: - Kijelölés

    func click(_ a: PhotoAsset, shift: Bool, command: Bool) {
        if shift, let anchor, let i = visibleIndex[anchor], let j = visibleIndex[a.id] {
            for k in min(i, j)...max(i, j) { selection.insert(visible[k].id) }
        } else if selection.contains(a.id) {
            selection.remove(a.id)
        } else {
            selection.insert(a.id)
        }
        _ = command
        anchor = a.id
    }

    /// Sorozat kijelölése (S billentyű): az utoljára kijelölt kép utáni (időben előző) képet
    /// MINDIG kijelöli – így egy nagyobb szünetet is át lehet lépni –, majd onnan egyesével
    /// továbbhalad, amíg két EGYMÁST KÖVETŐ kép között legfeljebb `maxGap` másodperc telik el.
    /// Visszaadja az újonnan kijelöltek számát.
    @discardableResult
    func selectBurst(maxGap: TimeInterval = 60) -> Int {
        guard let start = anchor, var i = visibleIndex[start] else { return 0 }
        selection.insert(start)
        guard i + 1 < visible.count else { return 0 }
        var added = 0
        // első lépés: feltétel nélkül
        i += 1
        if selection.insert(visible[i].id).inserted { added += 1 }
        while i + 1 < visible.count {
            let cur = visible[i], next = visible[i + 1]
            guard abs(cur.date.timeIntervalSince(next.date)) <= maxGap else { break }
            if selection.insert(next.id).inserted { added += 1 }
            i += 1
        }
        anchor = visible[i].id
        return added
    }

    // MARK: - Hónapléptetés (a lista elején a legújabb hónap van)

    enum MonthStep { case section(Int), year(Int) }

    /// Hová lép a ‹ (régebbi) vagy › (újabb) gomb. Évszűrőnél az év szélén a szomszéd évre vált.
    func step(from section: MonthSection, older: Bool) -> MonthStep? {
        guard let i = sectionIndex[section.id] else { return nil }
        let j = older ? i + 1 : i - 1
        if sections.indices.contains(j) { return .section(j) }
        guard let y = yearFilter, let k = years.firstIndex(where: { $0.year == y }) else { return nil }
        let nk = older ? k + 1 : k - 1          // a `years` csökkenő sorrendű
        return years.indices.contains(nk) ? .year(years[nk].year) : nil
    }

    func stepHelp(from section: MonthSection, older: Bool) -> String {
        switch step(from: section, older: older) {
        case .section(let j)?:
            let t = sections[j].title
            return (older ? "Előző hónap: " : "Következő hónap: ") + t.prefix(1).uppercased() + t.dropFirst()
        case .year(let y)?:
            return (older ? "Előző év: " : "Következő év: ") + String(y)
        case nil:
            return older ? "Nincs régebbi hónap" : "Nincs újabb hónap"
        }
    }

    func jump(from section: MonthSection, older: Bool) {
        switch step(from: section, older: older) {
        case .section(let j)?:
            scrollToSection?(j)
        case .year(let y)?:
            yearFilter = y   // újraépíti a hónapokat; a rács a tetejére (legújabb hónap) ugrik
            // Újabb évre lépve a sorrend az év legrégebbi hónapjával (januárral) folytatódik.
            if !older, !sections.isEmpty { pendingScrollSection = sections.count - 1 }
        case nil:
            break
        }
    }

    func selectAllVisible() { selection.formUnion(visible.map(\.id)) }
    func clearSelection() { selection = [] }
    func select(section: MonthSection, _ on: Bool) {
        if on { selection.formUnion(section.items.map(\.id)) } else { selection.subtract(section.items.map(\.id)) }
    }

    // MARK: - Letöltés

    func downloadSelected() {
        guard let conn = connection, let manifest, operation == nil else { return }
        let items = selectedAssets.sorted { $0.date < $1.date }
        guard !items.isEmpty else { return }
        let settings = self.settings
        do {
            try FileManager.default.createDirectory(at: settings.destination, withIntermediateDirectories: true)
        } catch {
            alert = ("A célmappa nem hozható létre", "\(settings.destinationPath)\n\(error.localizedDescription)")
            return
        }
        operation = Operation(title: "Letöltés előkészítése…")
        addLog("Letöltés indul: \(items.count) elem → \(settings.destinationPath)")
        let started = Date()

        Task.detached(priority: .userInitiated) {
            // Előszűrés: ami már ellenőrzötten megvan (a fájl a helyén, a rögzített mérettel),
            // azt nem járjuk végig egyenként – ez néhány ezredmásodperc még ezer elemre is.
            let pending = items.filter { !manifest.isVerified($0.uuid) }
            let alreadyHad = items.count - pending.count
            if alreadyHad > 0 {
                await MainActor.run { self.addLog("\(alreadyHad) elem már le van töltve – kihagyva.") }
            }
            let total = max(1, pending.reduce(Int64(0)) { $0 + max($1.fileSize, 1) })
            var ok = 0, skipped = alreadyHad, failed = 0
            var doneBytes: Int64 = 0
            var lastUI = Date.distantPast
            var lastSave = Date()
            var remainingBytes = total
            var transferBytes: Int64 = 0       // ténylegesen átvitt bájtok (Live Photo videóval, szerkesztett változattal együtt)
            var transferBase: Int64 = 0        // ugyanezen elemek eredeti fájlmérete (az arányosításhoz)
            var transferTime: TimeInterval = 0
            var transferCount = 0
            await MainActor.run { self.operation?.title = "Letöltés: 0 / \(pending.count)" }
            for (n, a) in pending.enumerated() {
                let cancelled = await MainActor.run { self.operation?.cancelled ?? true }
                if cancelled { break }
                let itemStart = Date()
                do {
                    let outcome: Downloader.Outcome = try await conn.run { afc in
                        let d = Downloader(afc: afc, settings: settings, manifest: manifest) { _ in }
                        return try d.download(a) { p in
                            if Date().timeIntervalSince(lastUI) > 0.2 {
                                lastUI = Date()
                                let frac = Double(doneBytes + min(p, max(a.fileSize, 1))) / Double(total)
                                Task { @MainActor in
                                    self.operation?.fraction = frac
                                    self.operation?.detail = a.filename
                                }
                            }
                        }
                    }
                    if outcome.skipped {
                        skipped += 1
                    } else {
                        ok += 1
                        transferBytes += outcome.bytes
                        transferBase += max(a.fileSize, 1)
                        transferTime += Date().timeIntervalSince(itemStart)
                        transferCount += 1
                    }
                    await MainActor.run {
                        self.downloaded.insert(a.uuid)
                        outcome.notes.forEach { self.addLog($0) }
                    }
                } catch {
                    failed += 1
                    await MainActor.run { self.addLog("HIBA – \(a.filename): \(error.localizedDescription)") }
                }
                doneBytes += max(a.fileSize, 1)
                remainingBytes -= max(a.fileSize, 1)
                if Date().timeIntervalSince(lastSave) > 10 { manifest.save(); lastSave = Date() }
                let frac = Double(doneBytes) / Double(total)
                // Becslés kb. 20 letöltött elem (vagy 20 mp) után, az eddigi átlagsebességből.
                var eta = ""
                if (transferCount >= 20 || transferTime > 20), transferTime > 0, transferBytes > 0 {
                    let rate = Double(transferBytes) / transferTime
                    let factor = Double(transferBytes) / Double(max(transferBase, 1))
                    let secs = Double(max(remainingBytes, 0)) * factor / rate
                    eta = "\(ByteCountFormatter.string(fromByteCount: Int64(rate), countStyle: .file))/s · \(AppModel.formatETA(secs))"
                }
                let etaText = eta
                await MainActor.run {
                    self.operation?.title = "Letöltés: \(n + 1) / \(pending.count)"
                    self.operation?.fraction = frac
                    self.operation?.eta = etaText
                }
            }
            if !pending.isEmpty { manifest.save() }
            let (ok2, skipped2, failed2) = (ok, skipped, failed)
            let transferBytes2 = transferBytes
            let hadTransfer = transferTime > 0
            await MainActor.run {
                let (ok, skipped, failed) = (ok2, skipped2, failed2)
                let wasCancelled = self.operation?.cancelled ?? false
                self.operation = nil
                if self.filter == .downloaded || self.filter == .notDownloaded { self.rebuild() }
                let elapsed = Date().timeIntervalSince(started)
                let speed = hadTransfer ? " – \(ByteCountFormatter.string(fromByteCount: transferBytes2, countStyle: .file)), átlag \(ByteCountFormatter.string(fromByteCount: Int64(Double(transferBytes2) / max(elapsed, 0.001)), countStyle: .file))/s" : ""
                let msg = "Letöltve: \(ok), már megvolt: \(skipped), hiba: \(failed)\(wasCancelled ? " (megszakítva)" : "") – idő: \(AppModel.formatDuration(elapsed))\(speed)"
                self.addLog(msg)
                self.alert = (failed > 0 ? "Letöltés kész, hibákkal" : "Letöltés kész", msg + (failed > 0 ? "\nRészletek a Naplóban." : ""))
            }
        }
    }

    // MARK: - Törlés

    struct DeletePlan {
        var deletable: [PhotoAsset]
        var notDownloaded: [PhotoAsset]
        var notInCatalog: [PhotoAsset]
        var keptFavorites: [PhotoAsset] = []
    }

    func planDelete() -> DeletePlan {
        var plan = DeletePlan(deletable: [], notDownloaded: [], notInCatalog: [])
        for a in selectedAssets {
            if settings.keepFavoritesOnPhone && a.isFavorite {
                plan.keptFavorites.append(a)
            } else if settings.deleteOnlyDownloaded, !(manifest?.isVerified(a.uuid) ?? false) {
                plan.notDownloaded.append(a)
            } else if !ptp.isReady || !ptp.hasItems(forUUID: a.uuid) {
                plan.notInCatalog.append(a)
            } else {
                plan.deletable.append(a)
            }
        }
        return plan
    }

    var ptpCanDelete: Bool { ptp.canDelete }

    func delete(_ requested: [PhotoAsset]) {
        guard !requested.isEmpty, operation == nil else { return }
        operation = Operation(title: "Törlés a telefonról: \(requested.count) elem")
        guard settings.keepFavoritesOnPhone else { performDelete(requested, keptFavorites: 0); return }
        // Biztonsági ellenőrzés: a kedvenceket közvetlenül törlés előtt frissen lekérdezzük a telefonról,
        // így az is megmarad, amit a program indítása óta jelöltél meg a telefonon.
        guard let conn = connection else { performDelete(requested.filter { !$0.isFavorite }, keptFavorites: 0); return }
        operation?.detail = "kedvencek ellenőrzése a telefonon…"
        let workDir = self.workDir
        Task {
            var phoneFavs: Set<Int64>?
            do {
                phoneFavs = try await conn.run { _ in try conn.currentFavoritePKs(workDir: workDir) }
            } catch {
                addLog("A kedvencek friss lekérdezése nem sikerült (\(error)) – a tárolt jelölések alapján hagyom ki őket.")
            }
            let items = requested.filter { a in
                !a.isFavorite && !(phoneFavs?.contains(a.id) ?? false)
            }
            let kept = requested.count - items.count
            if kept > 0 {
                addLog("Kedvencként a telefonon marad: \(kept) elem")
                // a közben kedvencnek jelölteket a listában is frissítjük
                if let phoneFavs {
                    for i in assets.indices where phoneFavs.contains(assets[i].id) { assets[i].isFavorite = true }
                }
            }
            performDelete(items, keptFavorites: kept)
        }
    }

    private func performDelete(_ items: [PhotoAsset], keptFavorites: Int) {
        guard !items.isEmpty else {
            operation = nil
            alert = ("Nincs törölt elem", "A kijelölt elemek mind kedvencek – a telefonon maradtak.")
            return
        }
        operation?.title = "Törlés a telefonról: \(items.count) elem"
        addLog("Törlés indul: \(items.count) elem")
        let byKey = Dictionary(items.map { ($0.uuid.uppercased(), $0) }, uniquingKeysWith: { a, _ in a })
        let batches = stride(from: 0, to: items.count, by: 100).map { Array(items[$0..<min($0 + 100, items.count)]) }
        var allDeleted = Set<String>()
        var allFailed: [String: String] = [:]

        func runBatch(_ i: Int) {
            guard i < batches.count, !(operation?.cancelled ?? true) else { return finish() }
            operation?.fraction = Double(i) / Double(batches.count)
            operation?.detail = "\(i * 100) / \(items.count)"
            let batch = batches[i].map { a in
                (uuid: a.uuid, filename: a.filename,
                 size: a.fileSize > 0 ? a.fileSize : (manifest?.entry(a.uuid)?.remoteSize ?? 0))
            }
            ptp.delete(assets: batch) { deleted, failed in
                allDeleted.formUnion(deleted)
                allFailed.merge(failed) { a, _ in a }
                runBatch(i + 1)
            }
        }

        func finish() {
            let removedIDs = Set(allDeleted.compactMap { byKey[$0]?.id })
            assets.removeAll { removedIDs.contains($0.id) }
            selection.subtract(removedIDs)
            rebuild()
            saveCache()
            for (k, why) in allFailed.sorted(by: { $0.key < $1.key }) {
                addLog("Nem törölhető – \(byKey[k]?.filename ?? k): \(why)")
            }
            for k in allDeleted.sorted() {
                if let a = byKey[k] { addLog("Törölve a telefonról: \(a.filename) (\(a.date.formatted(date: .abbreviated, time: .shortened)))") }
            }
            let wasCancelled = operation?.cancelled ?? false
            operation = nil
            let kept = keptFavorites > 0 ? ", kedvencként megtartva: \(keptFavorites)" : ""
            let msg = "Törölve a telefonról: \(allDeleted.count)\(kept), sikertelen: \(allFailed.count)\(wasCancelled ? " (megszakítva)" : "")"
            addLog(msg)
            alert = (allFailed.isEmpty ? "Törlés kész" : "Törlés kész, hibákkal", msg + (allFailed.isEmpty ? "" : "\nRészletek a Naplóban."))
        }

        runBatch(0)
    }

    func cancelOperation() { operation?.cancelled = true }

    nonisolated static func formatETA(_ s: Double) -> String {
        if s < 60 { return "kevesebb mint 1 perc van hátra" }
        let m = Int((s / 60).rounded())
        if m < 60 { return "kb. \(m) perc van hátra" }
        return "kb. \(m / 60) óra \(m % 60) perc van hátra"
    }

    nonisolated static func formatDuration(_ s: Double) -> String {
        let t = Int(s.rounded())
        if t < 60 { return "\(t) mp" }
        if t < 3600 { return "\(t / 60) perc \(t % 60) mp" }
        return "\(t / 3600) óra \(t % 3600 / 60) perc"
    }

    // MARK: - Egyéb

    /// Egy elem eredetijének megnyitása Előnézetben (ideiglenes másolatból).
    func preview(_ a: PhotoAsset) {
        guard let conn = connection else { return }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("iPhoneFotok-elonezet", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let target = dir.appendingPathComponent(a.filename)
        Task.detached {
            do {
                if !FileManager.default.fileExists(atPath: target.path) {
                    try await conn.run { afc in try afc.copyFile(a.remotePath, to: target) }
                }
                await MainActor.run { _ = NSWorkspace.shared.open(target) }
            } catch {
                await MainActor.run { self.addLog("Előnézet hiba: \(error)") }
            }
        }
    }

    func revealInFinder(_ a: PhotoAsset) {
        guard let e = manifest?.entry(a.uuid) else { return }
        NSWorkspace.shared.activateFileViewerSelecting(e.files.map { URL(fileURLWithPath: $0.path) })
    }

    func shutdown() {
        ptp.stop()
        disconnectQuietly()
    }
}
