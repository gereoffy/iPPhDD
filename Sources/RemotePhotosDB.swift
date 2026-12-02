import Foundation
import SQLite3

/// A telefon Photos.sqlite adatbázisa, amelyet lemásolás nélkül, lapszinten olvasunk AFC-n át.
/// A friss változásokat tartalmazó -wal fájlt helyben lemásoljuk, a többit igény szerint kérjük le.
final class RemotePhotosDB {
    /// Blokkgyorsítótárral ellátott olvasó a távoli fájlhoz.
    final class Reader {
        let afc: MobileDeviceAFC
        let ref: UInt64
        let size: Int64
        static var defaultBlockSize: Int64 = 32 * 1024
        let blockSize = Reader.defaultBlockSize
        private var cache: [Int64: Data] = [:]
        private(set) var bytesFetched: Int64 = 0
        /// Kb. 8 MB-onként meghívva a letöltött bájtok számával (folyamatjelzéshez).
        var onFetch: ((Int64) -> Void)?

        init(afc: MobileDeviceAFC, ref: UInt64, size: Int64) {
            self.afc = afc; self.ref = ref; self.size = size
        }

        private func block(_ i: Int64) -> Data? {
            if let d = cache[i] { return d }
            let start = i * blockSize
            let len = Int(min(blockSize, size - start))
            guard len > 0 else { return nil }
            var d = Data(count: len)
            let n = d.withUnsafeMutableBytes { afc.read(ref, offset: start, into: $0.baseAddress!, count: len) }
            guard n == len else { return nil }
            let before = bytesFetched
            bytesFetched += Int64(len)
            if let onFetch, before >> 23 != bytesFetched >> 23 { onFetch(bytesFetched) }
            cache[i] = d
            return d
        }

        func read(into buf: UnsafeMutableRawPointer, amt: Int, offset: Int64) -> Int {
            var done = 0
            while done < amt {
                let pos = offset + Int64(done)
                if pos >= size { break }
                let bi = pos / blockSize
                guard let data = block(bi) else { return -1 }
                let inBlock = Int(pos - bi * blockSize)
                let n = min(amt - done, data.count - inBlock)
                if n <= 0 { break }
                data.withUnsafeBytes { src in
                    (buf + done).copyMemory(from: src.baseAddress! + inBlock, byteCount: n)
                }
                done += n
            }
            return done
        }
    }

    private(set) var db: OpaquePointer?
    let reader: Reader
    private let workDir: URL

    /// - Parameters:
    ///   - afc: már kapcsolódott AFC kliens
    ///   - workDir: helyi munkakönyvtár (ide kerül a -wal másolata és egy helyőrző fájl)
    init(afc: MobileDeviceAFC, workDir: URL) throws {
        self.workDir = workDir
        let fm = FileManager.default
        try? fm.removeItem(at: workDir)
        try fm.createDirectory(at: workDir, withIntermediateDirectories: true)

        let remote = "/PhotoData/Photos.sqlite"
        guard let info = afc.fileInfo(remote), let size = Int64(info["st_size"] ?? "") else {
            throw AFCError.step("A Photos.sqlite nem érhető el", -3)
        }
        let local = workDir.appendingPathComponent("Photos.sqlite")
        // Helyőrző: a zároláshoz és a -shm fájlhoz kell, a tartalmát nem olvassuk.
        fm.createFile(atPath: local.path, contents: Data(count: 4096))
        // A WAL-t (friss változások) lemásoljuk. A telefon -shm fájlját szándékosan NEM,
        // az SQLite helyben újraépíti a WAL-ból.
        if afc.fileInfo(remote + "-wal") != nil {
            try afc.copyFile(remote + "-wal", to: workDir.appendingPathComponent("Photos.sqlite-wal"))
        }

        let ref = try afc.openForReading(remote)
        reader = Reader(afc: afc, ref: ref, size: size)

        let cb: afcvfs_read_fn = { ctx, buf, amt, off in
            guard let ctx, let buf else { return -1 }
            let r = Unmanaged<Reader>.fromOpaque(ctx).takeUnretainedValue()
            return Int32(r.read(into: buf, amt: Int(amt), offset: off))
        }
        let ctx = Unmanaged.passUnretained(reader).toOpaque()
        guard afcvfs_register("afcvfs", cb, ctx, size) == SQLITE_OK else {
            throw AFCError.step("SQLite VFS regisztrálása", -4)
        }
        var handle: OpaquePointer?
        let rc = sqlite3_open_v2(local.path, &handle, SQLITE_OPEN_READONLY, "afcvfs")
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "\(rc)"
            if let handle { sqlite3_close(handle) }
            throw AFCError.step("Adatbázis megnyitása: \(msg)", rc)
        }
        db = handle
        exec("PRAGMA query_only=1")
        exec("PRAGMA cache_size=-262144")
    }

    func close() {
        if let db { sqlite3_close(db) }
        db = nil
        reader.afc.closeFile(reader.ref)
        try? FileManager.default.removeItem(at: workDir)
    }

    @discardableResult
    func exec(_ sql: String) -> Bool {
        sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK
    }

    enum Value { case int(Int64), double(Double), text(String), null }

    /// Lekérdezés futtatása; minden sort a `row` blokknak ad át oszlopnév → érték szótárként.
    func query(_ sql: String, row: ([String: Value]) -> Void) throws {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw AFCError.step("SQL: \(String(cString: sqlite3_errmsg(db)))", -5)
        }
        defer { sqlite3_finalize(stmt) }
        let n = sqlite3_column_count(stmt)
        let names = (0..<n).map { String(cString: sqlite3_column_name(stmt, $0)) }
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw AFCError.step("SQL: \(String(cString: sqlite3_errmsg(db)))", rc) }
            var dict: [String: Value] = [:]
            for i in 0..<n {
                switch sqlite3_column_type(stmt, i) {
                case SQLITE_INTEGER: dict[names[Int(i)]] = .int(sqlite3_column_int64(stmt, i))
                case SQLITE_FLOAT: dict[names[Int(i)]] = .double(sqlite3_column_double(stmt, i))
                case SQLITE_TEXT: dict[names[Int(i)]] = .text(String(cString: sqlite3_column_text(stmt, i)))
                default: dict[names[Int(i)]] = .null
                }
            }
            row(dict)
        }
    }

    func columns(of table: String) -> Set<String> {
        var out = Set<String>()
        try? query("PRAGMA table_info(\(table))") { r in
            if case .text(let n)? = r["name"] { out.insert(n) }
        }
        return out
    }
}
