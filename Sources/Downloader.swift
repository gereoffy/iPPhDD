import Foundation

/// Letöltési beállítások.
struct DownloadSettings: Codable, Equatable {
    enum FolderScheme: String, Codable, CaseIterable, Identifiable {
        case yearMonth, yearMonthDay, flat
        var id: String { rawValue }
        var title: String {
            switch self {
            case .yearMonth: return "Év / Év-Hónap (2024/2024-05)"
            case .yearMonthDay: return "Év / Év-Hónap-Nap (2024/2024-05-17)"
            case .flat: return "Minden egy mappába"
            }
        }
    }

    var destinationPath: String = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("iPhone").path
    var folderScheme: FolderScheme = .yearMonth
    var includeEdited = true
    var includeLiveVideo = true
    var favoriteRating = true
    var favoriteFinderTag = true
    var favoriteTagName = "Kedvenc"
    var fillMissingGPS = true
    var setFileDates = true
    var deleteOnlyDownloaded = true
    var keepFavoritesOnPhone = true

    init() {}

    /// Hiányzó kulcsoknál (pl. egy újabb verzióban bevezetett beállításnál) az alapértéket használja,
    /// így a korábban mentett beállítások megmaradnak.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = DownloadSettings()
        destinationPath = try c.decodeIfPresent(String.self, forKey: .destinationPath) ?? d.destinationPath
        folderScheme = try c.decodeIfPresent(FolderScheme.self, forKey: .folderScheme) ?? d.folderScheme
        includeEdited = try c.decodeIfPresent(Bool.self, forKey: .includeEdited) ?? d.includeEdited
        includeLiveVideo = try c.decodeIfPresent(Bool.self, forKey: .includeLiveVideo) ?? d.includeLiveVideo
        favoriteRating = try c.decodeIfPresent(Bool.self, forKey: .favoriteRating) ?? d.favoriteRating
        favoriteFinderTag = try c.decodeIfPresent(Bool.self, forKey: .favoriteFinderTag) ?? d.favoriteFinderTag
        favoriteTagName = try c.decodeIfPresent(String.self, forKey: .favoriteTagName) ?? d.favoriteTagName
        fillMissingGPS = try c.decodeIfPresent(Bool.self, forKey: .fillMissingGPS) ?? d.fillMissingGPS
        setFileDates = try c.decodeIfPresent(Bool.self, forKey: .setFileDates) ?? d.setFileDates
        deleteOnlyDownloaded = try c.decodeIfPresent(Bool.self, forKey: .deleteOnlyDownloaded) ?? d.deleteOnlyDownloaded
        keepFavoritesOnPhone = try c.decodeIfPresent(Bool.self, forKey: .keepFavoritesOnPhone) ?? d.keepFavoritesOnPhone
    }

    var destination: URL { URL(fileURLWithPath: destinationPath, isDirectory: true) }

    func folder(for date: Date) -> URL {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
        let y = String(format: "%04d", c.year ?? 0), m = String(format: "%02d", c.month ?? 0), d = String(format: "%02d", c.day ?? 0)
        switch folderScheme {
        case .yearMonth: return destination.appendingPathComponent(y).appendingPathComponent("\(y)-\(m)")
        case .yearMonthDay: return destination.appendingPathComponent(y).appendingPathComponent("\(y)-\(m)-\(d)")
        case .flat: return destination
        }
    }

    static func load() -> DownloadSettings {
        guard let d = UserDefaults.standard.data(forKey: "settings"),
              let s = try? JSONDecoder().decode(DownloadSettings.self, from: d) else { return DownloadSettings() }
        return s
    }

    func save() {
        if let d = try? JSONEncoder().encode(self) { UserDefaults.standard.set(d, forKey: "settings") }
    }
}

/// Nyilvántartás arról, hogy melyik telefonos elemet hova töltöttük le, és mekkora lett a fájl.
/// Ez alapján dönti el a program, hogy egy elem „ellenőrzötten letöltött”-e (törlés előtt).
final class Manifest: @unchecked Sendable {
    struct File: Codable { var path: String; var size: Int64 }
    struct Entry: Codable { var files: [File]; var downloadedAt: Date; var remoteSize: Int64 }

    private let url: URL
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]

    init(udid: String) {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("iPhoneFotok", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appendingPathComponent("letoltve-\(udid).json")
        if let d = try? Data(contentsOf: url), let e = try? JSONDecoder().decode([String: Entry].self, from: d) {
            entries = e
        }
    }

    var downloadedUUIDs: Set<String> { lock.lock(); defer { lock.unlock() }; return Set(entries.keys) }

    func entry(_ uuid: String) -> Entry? { lock.lock(); defer { lock.unlock() }; return entries[uuid] }

    func record(_ uuid: String, _ e: Entry) { lock.lock(); entries[uuid] = e; lock.unlock() }

    func remove(_ uuid: String) { lock.lock(); entries[uuid] = nil; lock.unlock() }

    /// Igaz, ha minden letöltött fájl a helyén van, a rögzített mérettel.
    func isVerified(_ uuid: String) -> Bool {
        guard let e = entry(uuid), !e.files.isEmpty else { return false }
        let fm = FileManager.default
        return e.files.allSatisfy { f in
            guard let a = try? fm.attributesOfItem(atPath: f.path), let s = a[.size] as? NSNumber else { return false }
            return s.int64Value == f.size
        }
    }

    func save() {
        lock.lock(); let e = entries; lock.unlock()
        if let d = try? JSONEncoder().encode(e) { try? d.write(to: url, options: .atomic) }
    }
}

enum DownloadError: LocalizedError {
    case missingOnPhone(String)
    case sizeMismatch(String, Int64, Int64)
    var errorDescription: String? {
        switch self {
        case .missingOnPhone(let p): return "Nem található a telefonon: \(p)"
        case .sizeMismatch(let p, let a, let b): return "Méreteltérés (\(p)): \(a) ≠ \(b) bájt"
        }
    }
}

/// Egy elem letöltése a telefonról, metaadatokkal. A fő AFC-sorban fut.
struct Downloader {
    let afc: MobileDeviceAFC
    let settings: DownloadSettings
    let manifest: Manifest
    let log: (String) -> Void

    struct Outcome { var skipped = false; var bytes: Int64 = 0; var notes: [String] = [] }

    func download(_ a: PhotoAsset, progress: (Int64) -> Void) throws -> Outcome {
        var out = Outcome()
        if manifest.isVerified(a.uuid) { out.skipped = true; return out }

        let fm = FileManager.default
        let dir = settings.folder(for: a.date)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)

        guard let mainSize = afc.fileSize(a.remotePath) else { throw DownloadError.missingOnPhone(a.remotePath) }

        // Letöltendő fájlok: eredeti, Live Photo videó, szerkesztett változat(ok)
        var jobs: [(remote: String, name: String, size: Int64, role: Role)] = [(a.remotePath, a.filename, mainSize, .original)]
        if a.isLive && settings.includeLiveVideo {
            for ext in ["MOV", "mov"] {
                let p = "/\(a.directory)/\(a.baseName).\(ext)"
                if let s = afc.fileSize(p) { jobs.append((p, "\(a.baseName).\(ext)", s, .liveVideo)); break }
            }
        }
        if a.isEdited && settings.includeEdited {
            let adj = "/PhotoData/Mutations/\(a.directory)/\(a.baseName)/Adjustments"
            for f in (afc.listDirectory(adj) ?? []).sorted() where f.hasPrefix("FullSizeRender") {
                let ext = (f as NSString).pathExtension.uppercased()
                guard ["JPG", "JPEG", "HEIC", "MOV", "PNG"].contains(ext), let s = afc.fileSize("\(adj)/\(f)") else { continue }
                jobs.append(("\(adj)/\(f)", "\(a.editedBaseName).\(ext)", s, .edited))
            }
        }

        var files: [Manifest.File] = []
        var done: Int64 = 0
        for job in jobs {
            let target = try fetch(job.remote, name: job.name, expectedSize: job.size, into: dir) { p in progress(done + p) }
            done += job.size
            try finish(target, role: job.role, asset: a, notes: &out.notes)
            let size = ((try? fm.attributesOfItem(atPath: target.path))?[.size] as? NSNumber)?.int64Value ?? 0
            files.append(.init(path: target.path, size: size))
        }
        manifest.record(a.uuid, .init(files: files, downloadedAt: Date(), remoteSize: mainSize))
        out.bytes = done
        return out
    }

    enum Role { case original, liveVideo, edited }

    /// Letöltés ideiglenes névre, méret-ellenőrzés, majd átnevezés. Ha a célfájl már létezik
    /// és pontosan ugyanakkora, azt tekintjük a letöltött példánynak (nem duplikálunk).
    private func fetch(_ remote: String, name: String, expectedSize: Int64, into dir: URL,
                       progress: (Int64) -> Void) throws -> URL {
        let fm = FileManager.default
        var target = dir.appendingPathComponent(name)
        if let s = (try? fm.attributesOfItem(atPath: target.path))?[.size] as? NSNumber {
            if s.int64Value == expectedSize { return target }
            // Más fájl van ott ugyanezzel a névvel → egyedi név
            let base = (name as NSString).deletingPathExtension, ext = (name as NSString).pathExtension
            var n = 2
            repeat {
                target = dir.appendingPathComponent("\(base) (\(n)).\(ext)")
                n += 1
            } while fm.fileExists(atPath: target.path)
        }
        let tmp = dir.appendingPathComponent(".\(name).letoltes-\(UUID().uuidString.prefix(8))")
        defer { try? fm.removeItem(at: tmp) }
        try afc.copyFile(remote, to: tmp, progress: progress)
        let got = ((try? fm.attributesOfItem(atPath: tmp.path))?[.size] as? NSNumber)?.int64Value ?? -1
        guard got == expectedSize else { throw DownloadError.sizeMismatch(name, got, expectedSize) }
        try fm.moveItem(at: tmp, to: target)
        return target
    }

    /// Kedvenc-jelölés, hiányzó GPS pótlása, címke, dátum.
    private func finish(_ url: URL, role: Role, asset a: PhotoAsset, notes: inout [String]) throws {
        let rating: Int? = (a.isFavorite && settings.favoriteRating) ? 5 : nil
        let coord = (a.latitude != nil && a.longitude != nil)
            ? MetadataWriter.Coordinate(latitude: a.latitude!, longitude: a.longitude!) : nil

        if MetadataWriter.isImage(url) {
            var gpsToWrite: MetadataWriter.Coordinate?
            if settings.fillMissingGPS, let coord, !MetadataWriter.hasGPS(url) { gpsToWrite = coord }
            if rating != nil || gpsToWrite != nil {
                switch MetadataWriter.embed(into: url, rating: rating, gps: gpsToWrite) {
                case .embedded(let gpsWritten):
                    if gpsToWrite != nil {
                        if gpsWritten {
                            notes.append("GPS pótolva a telefon adatbázisából: \(url.lastPathComponent)")
                        } else {
                            try MetadataWriter.writeSidecar(for: url, rating: rating, gps: gpsToWrite)
                            notes.append("GPS .xmp oldalfájlba írva: \(url.lastPathComponent)")
                        }
                    }
                case .notPossible(let why):
                    try MetadataWriter.writeSidecar(for: url, rating: rating, gps: gpsToWrite)
                    notes.append("\(url.lastPathComponent): fájlba írás kihagyva (\(why)), .xmp oldalfájl készült")
                }
            }
        } else if role != .liveVideo, rating != nil {
            // Önálló videó: az értékelés .xmp oldalfájlba kerül (a Live Photo videója a képpel együtt jelölt).
            try MetadataWriter.writeSidecar(for: url, rating: rating, gps: nil)
        }

        if a.isFavorite && settings.favoriteFinderTag {
            MetadataWriter.addFinderTag(url, tag: settings.favoriteTagName)
        }
        if settings.setFileDates { MetadataWriter.setDates(url, date: a.date) }
    }
}
