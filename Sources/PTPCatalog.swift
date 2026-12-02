import Foundation
import ImageCaptureCore

/// Törlés a telefonról az Apple hivatalos ImageCaptureCore (PTP) felületén keresztül –
/// ugyanígy töröl az Image Capture is. Ez a telefon Fotók könyvtárából rendesen eltávolítja
/// az elemet (a közvetlen fájltörlés tönkretenné a könyvtárat, ezért azt nem használjuk).
///
/// A telefon ehhez először felsorolja az összes elemét, ami nagy könyvtárnál percekig is
/// tarthat; ez a háttérben fut, a böngészés és a letöltés közben is.
final class PTPCatalog: NSObject, ICDeviceBrowserDelegate, ICCameraDeviceDelegate {
    enum State: Equatable {
        case idle, searching, opening, loading(Int), ready(Int), failed(String)
        /// A lista látszik, de a telefon nem nyitott PTP-munkamenetet → törölni nem lehet.
        case blocked(Int)
    }

    private(set) var state: State = .idle { didSet { onChange?() } }
    var onChange: (() -> Void)?
    var onLog: ((String) -> Void)?
    /// Ha meg van adva, csak az ilyen sorozatszámú (UDID) eszközt használjuk.
    var preferredSerial: String?

    private let browser = ICDeviceBrowser()
    private var camera: ICCameraDevice?
    private var index: [String: [ICCameraFile]] = [:]
    private var fileCount = 0
    /// Valóban nyitott-e a PTP-munkamenet (GetStorageIDs-szel ellenőrizve). Enélkül az
    /// ImageCaptureCore csak a tárolt listát mutatja, és minden törlés „ReadOnly” hibát ad.
    private(set) var sessionOpen = false
    private var catalogComplete = false
    private var retryScheduled = false
    private var openAttempts = 0

    var isReady: Bool { if case .ready = state { return true }; return false }
    var canDelete: Bool { camera?.capabilities.contains(ICDeviceCapability.cameraDeviceCanDeleteOneFile.rawValue) ?? false }

    func start() {
        guard state == .idle || isFailed else { return }
        state = .searching
        browser.delegate = self
        let mask = ICDeviceTypeMask.camera.rawValue | ICDeviceLocationTypeMask.local.rawValue
        browser.browsedDeviceTypeMask = ICDeviceTypeMask(rawValue: mask)!
        browser.start()
    }

    private var isFailed: Bool { if case .failed = state { return true }; return false }

    func stop() {
        camera?.requestCloseSession()
        browser.stop()
        reset()
        state = .idle
    }

    private func reset() {
        camera = nil
        index = [:]
        fileCount = 0
        sessionOpen = false
        catalogComplete = false
        openAttempts = 0
    }

    private func updateState() {
        guard camera != nil else { state = .searching; return }
        if !sessionOpen { state = fileCount > 0 || catalogComplete ? .blocked(fileCount) : .opening; return }
        state = catalogComplete ? .ready(fileCount) : .loading(fileCount)
    }

    /// Ellenőrzi, hogy a munkamenet tényleg nyitva van-e (PTP GetStorageIDs → 0x2001 OK).
    private func verifySession(_ cam: ICCameraDevice, completion: @escaping (Bool) -> Void) {
        var d = Data()
        func u32(_ v: UInt32) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        func u16(_ v: UInt16) { withUnsafeBytes(of: v.littleEndian) { d.append(contentsOf: $0) } }
        u32(12); u16(1); u16(0x1004); u32(0)
        cam.requestSendPTPCommand(d, outData: nil) { _, resp, err in
            let rc: UInt16 = resp.count >= 8 ? resp.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 6, as: UInt16.self) } : 0
            DispatchQueue.main.async { completion(err == nil && rc == 0x2001) }
        }
    }

    /// Újrapróbálja a munkamenet megnyitását (pl. a telefon feloldása vagy újracsatlakoztatása után).
    private func scheduleReopen(after delay: TimeInterval) {
        guard !retryScheduled, let cam = camera else { return }
        retryScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            self.retryScheduled = false
            guard self.camera === cam, !self.sessionOpen else { return }
            self.openAttempts += 1
            cam.requestCloseSession()
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, self.camera === cam, !self.sessionOpen else { return }
                cam.requestOpenSession()
            }
        }
    }

    /// A PTP-elem melyik fotóhoz tartozik: a `relatedUUID` eleje a telefon Photos-adatbázisának
    /// ZUUID-ja (pl. "B930F24A-…/L0/001"). Az eredeti, a szerkesztett változat és a Live Photo
    /// videója ugyanazt kapja. (A fájlnevek nem egyediek: ugyanaz a név évente ismétlődik!)
    static func assetUUID(of f: ICCameraFile) -> String? {
        guard let r = f.relatedUUID, let first = r.split(separator: "/").first, first.count >= 32 else { return nil }
        return first.uppercased()
    }

    func items(forUUID uuid: String) -> [ICCameraFile] { index[uuid.uppercased()] ?? [] }
    func hasItems(forUUID uuid: String) -> Bool { !(index[uuid.uppercased()]?.isEmpty ?? true) }

    // MARK: - Törlés

    /// A megadott fotók összes PTP-fájljának törlése. Kulcs: a fotó UUID-ja.
    /// Biztonsági ellenőrzés: a UUID mellett vagy a fájlnévnek kell egyeznie, vagy (máshonnan mentett
    /// képeknél, ahol a PTP az eredeti fájlnevet mutatja) valamelyik PTP-fájl méretének bájtra pontosan.
    /// A befejezéskor a sikeresen törölt UUID-kat és a hibákat adja vissza (fő szálon).
    func delete(assets: [(uuid: String, filename: String, size: Int64)],
                completion: @escaping (_ deleted: Set<String>, _ failed: [String: String]) -> Void) {
        guard let camera, sessionOpen else {
            let why = camera == nil ? "A telefon nem elérhető" : "A telefon nem nyitott PTP-munkamenetet (húzd ki és dugd vissza, majd oldd fel)"
            completion([], Dictionary(assets.map { ($0.uuid.uppercased(), why) }, uniquingKeysWith: { a, _ in a }))
            return
        }
        var items: [ICCameraItem] = []
        var keyOf: [ObjectIdentifier: String] = [:]
        var failed: [String: String] = [:]
        for a in assets {
            let k = a.uuid.uppercased()
            let files = index[k] ?? []
            if files.isEmpty { failed[k] = "Nincs a telefon PTP-listájában"; continue }
            let want = PhotoAsset.normalizedBase(a.filename)
            let nameOK = files.allSatisfy { PhotoAsset.normalizedBase($0.name ?? "") == want }
            let sizeOK = a.size > 0 && files.contains { $0.fileSize == a.size }
            if !nameOK && !sizeOK {
                failed[k] = "Ellenőrzés sikertelen (\(a.filename) ≠ \(files.compactMap(\.name).joined(separator: ", "))) – kihagyva"
                continue
            }
            for f in files { items.append(f); keyOf[ObjectIdentifier(f)] = k }
        }
        guard !items.isEmpty else { completion([], failed); return }

        var failedItems: [String: String] = [:]
        _ = camera.requestDeleteFiles(items, deleteFailed: { failures in
            for (err, item) in failures {
                if let k = keyOf[ObjectIdentifier(item)] { failedItems[k] = err.rawValue }
            }
        }, completion: { [weak self] result, error in
            DispatchQueue.main.async {
                var deleted = Set<String>()
                for item in result[ICDeleteResult.successful] ?? [] {
                    if let k = keyOf[ObjectIdentifier(item)] { deleted.insert(k) }
                }
                if let error { self?.onLog?("Törlési hiba: \(error.localizedDescription)") }
                // Egy fotó csak akkor számít töröltnek, ha egyik fájlja sem hibázott. Ha a telefon a fotó
                // törlésekor a társfájlokat (pl. Live Photo videó) is eltávolította, a „hiányzik” hiba nem számít.
                for (k, v) in failedItems {
                    if deleted.contains(k), v == ICDeleteError.fileMissing.rawValue { continue }
                    deleted.remove(k)
                    failed[k] = v
                }
                for k in deleted { self?.index[k] = nil }
                completion(deleted, failed)
            }
        })
    }

    // MARK: - ICDeviceBrowserDelegate

    func deviceBrowser(_ browser: ICDeviceBrowser, didAdd device: ICDevice, moreComing: Bool) {
        onLog?("PTP eszköz: \(device.name ?? "?") (\(device.productKind ?? "?"), \(device.transportType ?? "?"), sorozatszám: \(device.serialNumberString ?? "-"))")
        guard camera == nil, let cam = device as? ICCameraDevice else { return }
        let kind = (cam.productKind ?? "") + (cam.name ?? "")
        guard kind.localizedCaseInsensitiveContains("iPhone") || kind.localizedCaseInsensitiveContains("iPad") else { return }
        if let want = preferredSerial, let serial = cam.serialNumberString, !serial.isEmpty {
            // Az ImageCaptureCore a sorozatszámot néha csonkítva adja vissza (egy vezető nulla
            // hiányzik), ezért csak a végét hasonlítjuk össze.
            let n: (String) -> String = { String($0.replacingOccurrences(of: "-", with: "").uppercased().suffix(12)) }
            guard n(want) == n(serial) else { onLog?("PTP: más eszköz, kihagyva"); return }
        }
        camera = cam
        cam.delegate = self
        // Eredeti fájlok (HEIC/HEVC) mutatása konvertált JPG helyett.
        cam.mediaPresentation = .originalAssets
        state = .opening
        onLog?("PTP munkamenet nyitása… (ha a telefon rákérdez, engedélyezd a fotók elérését)")
        cam.requestOpenSession()
    }

    func deviceBrowser(_ browser: ICDeviceBrowser, didRemove device: ICDevice, moreGoing: Bool) {
        if device === camera { reset(); state = .searching }
    }

    func deviceBrowserDidEnumerateLocalDevices(_ browser: ICDeviceBrowser) {
        if camera == nil { onLog?("PTP: a helyi eszközök felsorolása kész, iPhone nem található még.") }
    }

    // MARK: - ICDeviceDelegate

    func device(_ device: ICDevice, didOpenSessionWithError error: Error?) {
        guard let cam = camera, device === cam else { return }
        // Az iPhone a megnyitáskor gyakran „Please unlock” (-9943) hibát jelez, majd rögtön feloldja a
        // korlátozást, és a munkamenet mégis használható. Ezért nem a hibakódra, hanem egy tényleges
        // PTP-parancs (GetStorageIDs) eredményére hagyatkozunk.
        checkSession(cam, after: error == nil ? 0 : 2)
    }

    private var lastBlockedLog = Date.distantPast

    private func checkSession(_ cam: ICCameraDevice, after delay: TimeInterval) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, self.camera === cam, !self.sessionOpen else { return }
            self.verifySession(cam) { [weak self] ok in
                guard let self, self.camera === cam else { return }
                if ok {
                    if !self.sessionOpen { self.onLog?("PTP munkamenet megnyitva – a törlés használható.") }
                    self.sessionOpen = true
                } else {
                    self.sessionOpen = false
                    if Date().timeIntervalSince(self.lastBlockedLog) > 60 {
                        self.lastBlockedLog = Date()
                        self.onLog?("A telefon nem nyitott PTP-munkamenetet – 5 mp-enként újrapróbálom. Ha tartósan így marad: zárd be az Image Capture-t és a Fotókat, húzd ki és dugd vissza a kábelt; végső esetben Terminálban: killall mscamerad-xpc")
                    }
                    self.scheduleReopen(after: 5)
                }
                self.updateState()
            }
        }
    }

    func device(_ device: ICDevice, didCloseSessionWithError error: Error?) {}

    func didRemove(_ device: ICDevice) {
        if device === camera { reset(); state = .searching }
    }

    func device(_ device: ICDevice, didEncounterError error: Error?) {
        // A -9943 („Please unlock”) megnyitáskor rendszeresen jön, és a munkamenet ettől még
        // használható (ezt külön ellenőrizzük) – ezért nem naplózzuk, csak a többi hibát.
        if let error, (error as NSError).code != -9943, !error.localizedDescription.isEmpty {
            onLog?("PTP hiba: \(error.localizedDescription)")
        }
    }

    // MARK: - ICCameraDeviceDelegate

    func cameraDevice(_ camera: ICCameraDevice, didAdd items: [ICCameraItem]) {
        for case let f as ICCameraFile in items {
            fileCount += 1
            guard let k = Self.assetUUID(of: f) else { continue }
            index[k, default: []].append(f)
        }
        updateState()
    }

    func cameraDevice(_ camera: ICCameraDevice, didRemove items: [ICCameraItem]) {
        for case let f as ICCameraFile in items {
            fileCount -= 1
            guard let k = Self.assetUUID(of: f) else { continue }
            index[k]?.removeAll { $0 === f }
            if index[k]?.isEmpty == true { index[k] = nil }
        }
        updateState()
    }

    func deviceDidBecomeReady(withCompleteContentCatalog device: ICCameraDevice) {
        catalogComplete = true
        onLog?("PTP lista kész: \(fileCount) fájl." + (sessionOpen ? " A törlés elérhető." : ""))
        updateState()
    }

    // Bélyegképet és metaadatot nem kérünk PTP-n (lassú lenne), azt AFC-n olvassuk.
    func cameraDevice(_ cameraDevice: ICCameraDevice, shouldGetThumbnailOf item: ICCameraItem) -> Bool { false }
    func cameraDevice(_ cameraDevice: ICCameraDevice, shouldGetMetadataOf item: ICCameraItem) -> Bool { false }

    func cameraDevice(_ camera: ICCameraDevice, didReceiveThumbnail thumbnail: CGImage?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceiveMetadata metadata: [AnyHashable: Any]?, for item: ICCameraItem, error: Error?) {}
    func cameraDevice(_ camera: ICCameraDevice, didRenameItems items: [ICCameraItem]) {}
    func cameraDeviceDidChangeCapability(_ camera: ICCameraDevice) {}
    func cameraDevice(_ camera: ICCameraDevice, didReceivePTPEvent eventData: Data) {}
    func cameraDeviceDidRemoveAccessRestriction(_ device: ICDevice) {
        if let cam = camera, !sessionOpen { checkSession(cam, after: 1) }
    }
    func cameraDeviceDidEnableAccessRestriction(_ device: ICDevice) {}
}
