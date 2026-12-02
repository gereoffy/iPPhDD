import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Metaadatok írása a letöltött fájlokba.
///
/// Alapelv: a fájl képi tartalmát SOHA nem tömörítjük újra. Az ImageIO
/// `CGImageDestinationCopyImageSource` függvényével csak a metaadat-blokkot egészítjük ki,
/// majd ellenőrizzük, hogy semmi nem veszett el (képek száma, méret, HDR/mélységi
/// segédképek, Apple MakerNote, EXIF dátum, meglévő GPS). Ha bármi eltér, az eredeti
/// fájl változatlan marad, és helyette egy .xmp oldalfájl készül.
enum MetadataWriter {
    struct Coordinate { let latitude: Double; let longitude: Double }

    // MARK: - Lekérdezés

    static func isImage(_ url: URL) -> Bool {
        guard let t = UTType(filenameExtension: url.pathExtension) else { return false }
        return t.conforms(to: .image)
    }

    static func hasGPS(_ url: URL) -> Bool {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let p = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let gps = p[kCGImagePropertyGPSDictionary] as? [CFString: Any] else { return false }
        return gps[kCGImagePropertyGPSLatitude] != nil && gps[kCGImagePropertyGPSLongitude] != nil
    }

    // MARK: - Beágyazás a fájlba

    enum EmbedOutcome { case embedded(gpsWritten: Bool), notPossible(String) }

    /// Értékelés (xmp:Rating) és/vagy GPS beírása a képfájlba, veszteségmentesen.
    static func embed(into url: URL, rating: Int?, gps: Coordinate?) -> EmbedOutcome {
        guard rating != nil || gps != nil else { return .embedded(gpsWritten: false) }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(src) else { return .notPossible("nem olvasható kép") }

        let meta = CGImageMetadataCreateMutable()
        if let rating {
            CGImageMetadataSetValueWithPath(meta, nil, "xmp:Rating" as CFString, rating as CFNumber)
        }
        if let gps {
            let pairs: [(CFString, CFTypeRef)] = [
                (kCGImagePropertyGPSLatitude, abs(gps.latitude) as CFNumber),
                (kCGImagePropertyGPSLatitudeRef, (gps.latitude >= 0 ? "N" : "S") as CFString),
                (kCGImagePropertyGPSLongitude, abs(gps.longitude) as CFNumber),
                (kCGImagePropertyGPSLongitudeRef, (gps.longitude >= 0 ? "E" : "W") as CFString),
            ]
            for (k, v) in pairs {
                CGImageMetadataSetValueMatchingImageProperty(meta, kCGImagePropertyGPSDictionary, k, v)
            }
        }

        let tmp = url.deletingLastPathComponent()
            .appendingPathComponent(".\(url.lastPathComponent).meta-\(UUID().uuidString.prefix(8))")
        defer { try? FileManager.default.removeItem(at: tmp) }
        guard let dst = CGImageDestinationCreateWithURL(tmp as CFURL, type, CGImageSourceGetCount(src), nil) else {
            return .notPossible("nem írható formátum")
        }
        let opts: [CFString: Any] = [kCGImageDestinationMetadata: meta, kCGImageDestinationMergeMetadata: true]
        var err: Unmanaged<CFError>?
        guard CGImageDestinationCopyImageSource(dst, src, opts as CFDictionary, &err) else {
            let msg = err.map { ($0.takeRetainedValue() as Error).localizedDescription } ?? "ismeretlen hiba"
            return .notPossible("az ImageIO nem tudta beírni (\(msg))")
        }
        let check = verify(original: url, originalSource: src, written: tmp, rating: rating, gpsRequested: gps != nil)
        guard check.ok else { return .notPossible(check.reason) }
        do {
            _ = try FileManager.default.replaceItemAt(url, withItemAt: tmp)
        } catch {
            return .notPossible("csere sikertelen: \(error.localizedDescription)")
        }
        return .embedded(gpsWritten: check.gpsPresent)
    }

    private static let auxTypes: [CFString] = {
        var t: [CFString] = [
            kCGImageAuxiliaryDataTypeDepth, kCGImageAuxiliaryDataTypeDisparity,
            kCGImageAuxiliaryDataTypePortraitEffectsMatte,
            kCGImageAuxiliaryDataTypeSemanticSegmentationSkinMatte,
            kCGImageAuxiliaryDataTypeSemanticSegmentationHairMatte,
            kCGImageAuxiliaryDataTypeSemanticSegmentationTeethMatte,
            kCGImageAuxiliaryDataTypeSemanticSegmentationGlassesMatte,
            kCGImageAuxiliaryDataTypeSemanticSegmentationSkyMatte,
            kCGImageAuxiliaryDataTypeHDRGainMap,
        ]
        t.append(kCGImageAuxiliaryDataTypeISOGainMap)
        return t
    }()

    private static func verify(original: URL, originalSource src: CGImageSource, written: URL,
                               rating: Int?, gpsRequested: Bool) -> (ok: Bool, reason: String, gpsPresent: Bool) {
        guard let out = CGImageSourceCreateWithURL(written as CFURL, nil) else { return (false, "ellenőrzés: nem olvasható", false) }
        guard CGImageSourceGetCount(out) == CGImageSourceGetCount(src) else { return (false, "ellenőrzés: képek száma eltér", false) }
        guard CGImageSourceGetType(out) as String? == CGImageSourceGetType(src) as String? else { return (false, "ellenőrzés: formátum eltér", false) }

        let p0 = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] ?? [:]
        let p1 = CGImageSourceCopyPropertiesAtIndex(out, 0, nil) as? [CFString: Any] ?? [:]
        for k in [kCGImagePropertyPixelWidth, kCGImagePropertyPixelHeight, kCGImagePropertyOrientation] {
            if (p0[k] as? NSNumber) != (p1[k] as? NSNumber) { return (false, "ellenőrzés: \(k) eltér", false) }
        }
        let exif0 = p0[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let exif1 = p1[kCGImagePropertyExifDictionary] as? [CFString: Any]
        if (exif0?[kCGImagePropertyExifDateTimeOriginal] as? String) != (exif1?[kCGImagePropertyExifDateTimeOriginal] as? String) {
            return (false, "ellenőrzés: EXIF dátum eltér", false)
        }
        if (p0[kCGImagePropertyMakerAppleDictionary] != nil) != (p1[kCGImagePropertyMakerAppleDictionary] != nil) {
            return (false, "ellenőrzés: Apple MakerNote elveszett", false)
        }
        let hadGPS = p0[kCGImagePropertyGPSDictionary] != nil
        let hasGPSNow = (p1[kCGImagePropertyGPSDictionary] as? [CFString: Any])?[kCGImagePropertyGPSLatitude] != nil
        if hadGPS && !hasGPSNow { return (false, "ellenőrzés: GPS elveszett", false) }
        for t in auxTypes {
            let a = CGImageSourceCopyAuxiliaryDataInfoAtIndex(src, 0, t) != nil
            let b = CGImageSourceCopyAuxiliaryDataInfoAtIndex(out, 0, t) != nil
            if a != b { return (false, "ellenőrzés: segédkép (\(t)) elveszett", false) }
        }
        if let rating {
            guard let m = CGImageSourceCopyMetadataAtIndex(out, 0, nil),
                  let v = CGImageMetadataCopyStringValueWithPath(m, nil, "xmp:Rating" as CFString) as String?,
                  Int(v) == rating else { return (false, "ellenőrzés: értékelés nem olvasható vissza", false) }
        }
        let s0 = (try? original.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        let s1 = (try? written.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        if s1 < s0 - max(16_384, s0 / 100) { return (false, "ellenőrzés: a fájl gyanúsan kisebb lett (\(s0) → \(s1))", false) }
        _ = gpsRequested
        return (true, "", hasGPSNow)
    }

    // MARK: - XMP oldalfájl

    /// `IMG_1234.xmp` oldalfájl írása (Lightroom, Capture One, digiKam, Apple Fotók is olvassa).
    static func writeSidecar(for url: URL, rating: Int?, gps: Coordinate?) throws {
        var attrs: [String] = []
        if let rating { attrs.append("xmp:Rating=\"\(rating)\"") }
        if let gps {
            attrs.append("exif:GPSLatitude=\"\(xmpCoord(gps.latitude, pos: "N", neg: "S"))\"")
            attrs.append("exif:GPSLongitude=\"\(xmpCoord(gps.longitude, pos: "E", neg: "W"))\"")
            attrs.append("exif:GPSVersionID=\"2.2.0.0\"")
        }
        guard !attrs.isEmpty else { return }
        let xml = """
            <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
            <x:xmpmeta xmlns:x="adobe:ns:meta/">
             <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
              <rdf:Description rdf:about=""
                xmlns:xmp="http://ns.adobe.com/xap/1.0/"
                xmlns:exif="http://ns.adobe.com/exif/1.0/"
                \(attrs.joined(separator: "\n    "))/>
             </rdf:RDF>
            </x:xmpmeta>
            <?xpacket end="w"?>

            """
        let side = url.deletingPathExtension().appendingPathExtension("xmp")
        try xml.write(to: side, atomically: true, encoding: .utf8)
    }

    private static func xmpCoord(_ v: Double, pos: String, neg: String) -> String {
        let a = abs(v)
        let deg = Int(a)
        let min = (a - Double(deg)) * 60
        return String(format: "%d,%.6f%@", deg, min, v >= 0 ? pos : neg)
    }

    // MARK: - Finder-címke és dátumok

    static func addFinderTag(_ url: URL, tag: String) {
        let current = (try? url.resourceValues(forKeys: [.tagNamesKey]).tagNames) ?? []
        guard !current.contains(tag) else { return }
        try? (url as NSURL).setResourceValue(current + [tag], forKey: .tagNamesKey)
    }

    static func setDates(_ url: URL, date: Date) {
        try? FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: url.path)
    }
}
