import Foundation

/// Minimális AFC (Apple File Conduit) kliens az Apple saját, macOS-be épített
/// MobileDevice.framework-jén keresztül (nincs szükség külső függőségre).
/// Csak OLVASÁSRA használjuk: a telefon fotó-adatbázisát (Photos.sqlite) másoljuk le,
/// hogy megtudjuk, mely képek kedvencek, és milyen helyadat tartozik hozzájuk.
///
/// Mivel privát API, a főprogram ezt egy külön segédfolyamatban futtatja,
/// így egy esetleges hiba nem viszi magával az alkalmazást.
enum AFCError: Error, CustomStringConvertible {
    case frameworkMissing
    case symbolMissing(String)
    case noDevice
    case step(String, Int32)

    var description: String {
        switch self {
        case .frameworkMissing: return "A MobileDevice.framework nem tölthető be."
        case .symbolMissing(let s): return "Hiányzó MobileDevice függvény: \(s)"
        case .noDevice: return "Nem található USB-n csatlakoztatott, megbízhatónak jelölt iPhone."
        case .step(let s, let code): return "\(s) sikertelen (kód: \(String(format: "0x%08x", code)))"
        }
    }
}

final class MobileDeviceAFC {
    typealias Ptr = UnsafeMutableRawPointer

    private typealias NotifCallback = @convention(c) (Ptr?, Ptr?) -> Void
    private typealias FnSubscribe = @convention(c) (NotifCallback, UInt32, UInt32, Ptr?, UnsafeMutablePointer<Ptr?>) -> Int32
    private typealias FnDevInt = @convention(c) (Ptr) -> Int32
    private typealias FnDevRetain = @convention(c) (Ptr) -> Ptr?
    private typealias FnCopyId = @convention(c) (Ptr) -> Unmanaged<CFString>?
    private typealias FnCopyValue = @convention(c) (Ptr, CFString?, CFString?) -> Unmanaged<CFTypeRef>?
    private typealias FnSecureStart = @convention(c) (Ptr, CFString, CFDictionary?, UnsafeMutablePointer<Ptr?>) -> Int32
    private typealias FnSvcSocket = @convention(c) (Ptr) -> Int32
    private typealias FnSvcCtx = @convention(c) (Ptr) -> Ptr?
    private typealias FnSvcInvalidate = @convention(c) (Ptr) -> Int32
    private typealias FnAFCOpen = @convention(c) (Int32, UInt32, UnsafeMutablePointer<Ptr?>) -> Int32
    private typealias FnAFCClose = @convention(c) (Ptr) -> Int32
    private typealias FnAFCInfoOpen = @convention(c) (Ptr, UnsafePointer<CChar>, UnsafeMutablePointer<Ptr?>) -> Int32
    private typealias FnAFCKVRead = @convention(c) (Ptr, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32
    private typealias FnAFCKVClose = @convention(c) (Ptr) -> Int32
    private typealias FnAFCDirOpen = @convention(c) (Ptr, UnsafePointer<CChar>, UnsafeMutablePointer<Ptr?>) -> Int32
    private typealias FnAFCDirRead = @convention(c) (Ptr, Ptr, UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>) -> Int32
    private typealias FnAFCDirClose = @convention(c) (Ptr, Ptr) -> Int32
    private typealias FnAFCFileOpen = @convention(c) (Ptr, UnsafePointer<CChar>, UInt64, UnsafeMutablePointer<UInt64>) -> Int32
    private typealias FnAFCFileRead = @convention(c) (Ptr, UInt64, Ptr, UnsafeMutablePointer<Int>) -> Int32
    private typealias FnAFCFileClose = @convention(c) (Ptr, UInt64) -> Int32
    private typealias FnAFCFileSeek = @convention(c) (Ptr, UInt64, Int64, UInt64) -> Int32

    private let handle: UnsafeMutableRawPointer
    private let subscribe: FnSubscribe
    private let deviceConnect: FnDevInt
    private let deviceDisconnect: FnDevInt
    private let deviceIsPaired: FnDevInt
    private let deviceValidatePairing: FnDevInt
    private let deviceStartSession: FnDevInt
    private let deviceStopSession: FnDevInt
    private let deviceInterfaceType: FnDevInt
    private let deviceRetain: FnDevRetain
    private let copyIdentifier: FnCopyId
    private let copyValue: FnCopyValue
    private let secureStartService: FnSecureStart
    private let svcSocket: FnSvcSocket
    private let svcSecureCtx: FnSvcCtx
    private let svcInvalidate: FnSvcInvalidate
    private let afcOpen: FnAFCOpen
    private let afcClose: FnAFCClose
    private let afcInfoOpen: FnAFCInfoOpen
    private let afcKVRead: FnAFCKVRead
    private let afcKVClose: FnAFCKVClose
    private let afcDirOpen: FnAFCDirOpen
    private let afcDirRead: FnAFCDirRead
    private let afcDirClose: FnAFCDirClose
    private let afcFileOpen: FnAFCFileOpen
    private let afcFileRead: FnAFCFileRead
    private let afcFileClose: FnAFCFileClose
    private let afcFileSeek: FnAFCFileSeek

    private var device: Ptr?
    private var service: Ptr?
    private var afc: Ptr?

    init() throws {
        let paths = [
            "/Library/Apple/System/Library/PrivateFrameworks/MobileDevice.framework/MobileDevice",
            "/System/Library/PrivateFrameworks/MobileDevice.framework/MobileDevice",
        ]
        guard let h = paths.lazy.compactMap({ dlopen($0, RTLD_NOW) }).first else { throw AFCError.frameworkMissing }
        handle = h
        func sym<T>(_ name: String, _: T.Type) throws -> T {
            guard let p = dlsym(h, name) else { throw AFCError.symbolMissing(name) }
            return unsafeBitCast(p, to: T.self)
        }
        subscribe = try sym("AMDeviceNotificationSubscribe", FnSubscribe.self)
        deviceConnect = try sym("AMDeviceConnect", FnDevInt.self)
        deviceDisconnect = try sym("AMDeviceDisconnect", FnDevInt.self)
        deviceIsPaired = try sym("AMDeviceIsPaired", FnDevInt.self)
        deviceValidatePairing = try sym("AMDeviceValidatePairing", FnDevInt.self)
        deviceStartSession = try sym("AMDeviceStartSession", FnDevInt.self)
        deviceStopSession = try sym("AMDeviceStopSession", FnDevInt.self)
        deviceInterfaceType = try sym("AMDeviceGetInterfaceType", FnDevInt.self)
        deviceRetain = try sym("AMDeviceRetain", FnDevRetain.self)
        copyIdentifier = try sym("AMDeviceCopyDeviceIdentifier", FnCopyId.self)
        copyValue = try sym("AMDeviceCopyValue", FnCopyValue.self)
        secureStartService = try sym("AMDeviceSecureStartService", FnSecureStart.self)
        svcSocket = try sym("AMDServiceConnectionGetSocket", FnSvcSocket.self)
        svcSecureCtx = try sym("AMDServiceConnectionGetSecureIOContext", FnSvcCtx.self)
        svcInvalidate = try sym("AMDServiceConnectionInvalidate", FnSvcInvalidate.self)
        afcOpen = try sym("AFCConnectionOpen", FnAFCOpen.self)
        afcClose = try sym("AFCConnectionClose", FnAFCClose.self)
        afcInfoOpen = try sym("AFCFileInfoOpen", FnAFCInfoOpen.self)
        afcKVRead = try sym("AFCKeyValueRead", FnAFCKVRead.self)
        afcKVClose = try sym("AFCKeyValueClose", FnAFCKVClose.self)
        afcDirOpen = try sym("AFCDirectoryOpen", FnAFCDirOpen.self)
        afcDirRead = try sym("AFCDirectoryRead", FnAFCDirRead.self)
        afcDirClose = try sym("AFCDirectoryClose", FnAFCDirClose.self)
        afcFileOpen = try sym("AFCFileRefOpen", FnAFCFileOpen.self)
        afcFileRead = try sym("AFCFileRefRead", FnAFCFileRead.self)
        afcFileClose = try sym("AFCFileRefClose", FnAFCFileClose.self)
        afcFileSeek = try sym("AFCFileRefSeek", FnAFCFileSeek.self)
    }

    // MARK: - Eszköz keresése

    private final class Collector {
        let lock = NSLock()
        var devices: [MobileDeviceAFC.Ptr] = []
        var retain: (MobileDeviceAFC.Ptr) -> MobileDeviceAFC.Ptr? = { $0 }
        func snapshot() -> [MobileDeviceAFC.Ptr] { lock.lock(); defer { lock.unlock() }; return devices }
    }

    /// A telefon neve (pl. „Árpi iPhone-ja”), a kapcsolódás után érhető el.
    private(set) var deviceName: String?

    /// Megkeresi a csatlakoztatott eszközöket (USB-t előnyben részesítve), és kiválasztja
    /// a megadott UDID-jűt (vagy ha nincs megadva, az elsőt). Visszaadja az UDID-t.
    func connect(udid wanted: String?, timeout: TimeInterval = 5) throws -> String {
        let collector = Collector()
        collector.retain = { [deviceRetain] in deviceRetain($0) }
        let ctx = Unmanaged.passRetained(collector).toOpaque()

        let cb: NotifCallback = { info, arg in
            guard let info, let arg else { return }
            let dev = info.load(as: MobileDeviceAFC.Ptr?.self)
            let msg = info.load(fromByteOffset: MemoryLayout<UnsafeRawPointer>.size, as: UInt32.self)
            let c = Unmanaged<Collector>.fromOpaque(arg).takeUnretainedValue()
            if msg == 1, let dev, let retained = c.retain(dev) {
                c.lock.lock(); c.devices.append(retained); c.lock.unlock()
            }
        }
        var notification: Ptr?
        let rc = subscribe(cb, 0, 0, ctx, &notification)
        guard rc == 0 else {
            Unmanaged<Collector>.fromOpaque(ctx).release()
            throw AFCError.step("AMDeviceNotificationSubscribe", rc)
        }
        defer {
            // A feliratkozást nem szüntetjük meg (a visszahívás a fő szálon is érkezhet még),
            // ezért a gyűjtőt sem szabadítjuk fel: ez kapcsolódásonként néhány bájt.
            _ = notification
        }

        let norm: (String) -> String = { $0.replacingOccurrences(of: "-", with: "").uppercased() }
        let deadline = Date().addingTimeInterval(timeout)
        var chosen: (Ptr, String)?
        while Date() < deadline {
            if CFRunLoopRunInMode(.defaultMode, 0.2, false) == .finished { usleep(100_000) }
            let candidates = collector.snapshot().compactMap { d -> (Ptr, String, Int32)? in
                guard let id = copyIdentifier(d)?.takeRetainedValue() as String? else { return nil }
                return (d, id, deviceInterfaceType(d))
            }
            let matching = candidates.filter { wanted == nil || norm($0.1) == norm(wanted!) }
            // 1 = USB, 2 = Wi-Fi. Az USB kapcsolatot részesítjük előnyben.
            if let usb = matching.first(where: { $0.2 == 1 }) { chosen = (usb.0, usb.1); break }
            if let any = matching.first, Date().addingTimeInterval(1.5) > deadline { chosen = (any.0, any.1); break }
        }
        guard let (dev, id) = chosen else { throw AFCError.noDevice }
        device = dev

        var r = deviceConnect(dev)
        guard r == 0 else { throw AFCError.step("Kapcsolódás az eszközhöz", r) }
        guard deviceIsPaired(dev) != 0 else {
            throw AFCError.step("Párosítás (a telefonon nyomj a „Megbízom” gombra)", -1)
        }
        r = deviceValidatePairing(dev)
        guard r == 0 else { throw AFCError.step("Párosítás ellenőrzése", r) }
        r = deviceStartSession(dev)
        guard r == 0 else { throw AFCError.step("Munkamenet indítása (oldd fel a telefont)", r) }
        deviceName = copyValue(dev, nil, "DeviceName" as CFString)?.takeRetainedValue() as? String
        var svc: Ptr?
        r = secureStartService(dev, "com.apple.afc" as CFString, nil, &svc)
        _ = deviceStopSession(dev)
        guard r == 0, let svc else { throw AFCError.step("AFC szolgáltatás indítása", r) }
        service = svc
        if svcSecureCtx(svc) != nil {
            // Az AFC szolgáltatás normál esetben nem titkosított; ha mégis, nem támogatjuk.
            throw AFCError.step("AFC titkosított csatorna (nem támogatott)", -2)
        }
        var conn: Ptr?
        r = afcOpen(svcSocket(svc), 0, &conn)
        guard r == 0, let conn else { throw AFCError.step("AFC kapcsolat megnyitása", r) }
        afc = conn
        return id
    }

    func close() {
        if let afc { _ = afcClose(afc) }
        if let service { _ = svcInvalidate(service) }
        if let device { _ = deviceDisconnect(device) }
        afc = nil; service = nil; device = nil
    }

    deinit { close() }

    // MARK: - Fájlműveletek

    func fileInfo(_ path: String) -> [String: String]? {
        guard let afc else { return nil }
        var dict: Ptr?
        guard afcInfoOpen(afc, path, &dict) == 0, let dict else { return nil }
        defer { _ = afcKVClose(dict) }
        var out: [String: String] = [:]
        while true {
            var k: UnsafeMutablePointer<CChar>?
            var v: UnsafeMutablePointer<CChar>?
            guard afcKVRead(dict, &k, &v) == 0, let k, let v else { break }
            out[String(cString: k)] = String(cString: v)
        }
        return out
    }

    /// A fájl mérete bájtban, vagy nil, ha nem létezik.
    func fileSize(_ path: String) -> Int64? {
        guard let info = fileInfo(path), info["st_ifmt"] == "S_IFREG" else { return nil }
        return Int64(info["st_size"] ?? "")
    }

    /// Kisebb fájl (pl. bélyegkép) teljes beolvasása a memóriába.
    func readWholeFile(_ path: String, maxSize: Int = 8 << 20) -> Data? {
        guard let afc else { return nil }
        var ref: UInt64 = 0
        guard afcFileOpen(afc, path, 1, &ref) == 0 else { return nil }
        defer { _ = afcFileClose(afc, ref) }
        var data = Data()
        let chunk = 256 * 1024
        let buf = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buf.deallocate() }
        while data.count < maxSize {
            var len = chunk
            guard afcFileRead(afc, ref, buf, &len) == 0 else { return nil }
            if len == 0 { break }
            data.append(buf.assumingMemoryBound(to: UInt8.self), count: len)
        }
        return data
    }

    func listDirectory(_ path: String) -> [String]? {
        guard let afc else { return nil }
        var dir: Ptr?
        guard afcDirOpen(afc, path, &dir) == 0, let dir else { return nil }
        defer { _ = afcDirClose(afc, dir) }
        var out: [String] = []
        while true {
            var name: UnsafeMutablePointer<CChar>?
            guard afcDirRead(afc, dir, &name) == 0, let name else { break }
            let s = String(cString: name)
            if s != "." && s != ".." { out.append(s) }
        }
        return out
    }

    // MARK: - Véletlen hozzáférésű olvasás (az adatbázis lapjaihoz)

    func openForReading(_ remote: String) throws -> UInt64 {
        guard let afc else { throw AFCError.noDevice }
        var ref: UInt64 = 0
        let r = afcFileOpen(afc, remote, 1, &ref)
        guard r == 0 else { throw AFCError.step("Fájl megnyitása: \(remote)", r) }
        return ref
    }

    func closeFile(_ ref: UInt64) {
        if let afc { _ = afcFileClose(afc, ref) }
    }

    /// `count` bájt olvasása `offset` pozíciótól. Visszaadja a ténylegesen olvasott bájtok számát.
    func read(_ ref: UInt64, offset: Int64, into buf: UnsafeMutableRawPointer, count: Int) -> Int {
        guard let afc, afcFileSeek(afc, ref, offset, 0) == 0 else { return -1 }
        var done = 0
        while done < count {
            var len = count - done
            guard afcFileRead(afc, ref, buf + done, &len) == 0 else { return -1 }
            if len == 0 { break }
            done += len
        }
        return done
    }

    /// Fájl letöltése a telefonról. A `progress` a már átvitt bájtok számát kapja.
    func copyFile(_ remote: String, to local: URL, progress: (Int64) -> Void = { _ in }) throws {
        guard let afc else { throw AFCError.noDevice }
        var ref: UInt64 = 0
        let r = afcFileOpen(afc, remote, 1 /* olvasás */, &ref)
        guard r == 0 else { throw AFCError.step("Fájl megnyitása: \(remote)", r) }
        defer { _ = afcFileClose(afc, ref) }
        FileManager.default.createFile(atPath: local.path, contents: nil)
        let fh = try FileHandle(forWritingTo: local)
        defer { try? fh.close() }
        let chunk = 1 << 20
        let buf = UnsafeMutableRawPointer.allocate(byteCount: chunk, alignment: 16)
        defer { buf.deallocate() }
        var total: Int64 = 0
        while true {
            var len = chunk
            let rr = afcFileRead(afc, ref, buf, &len)
            guard rr == 0 else { throw AFCError.step("Fájl olvasása: \(remote)", rr) }
            if len == 0 { break }
            try fh.write(contentsOf: Data(bytesNoCopy: buf, count: len, deallocator: .none))
            total += Int64(len)
            progress(total)
        }
    }
}
