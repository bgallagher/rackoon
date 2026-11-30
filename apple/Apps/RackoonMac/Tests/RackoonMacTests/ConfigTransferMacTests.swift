import CoreImage
import Foundation
import XCTest
import RackoonCore
@testable import RackoonMac

@MainActor
final class ConfigTransferMacTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("rk-keys-\(UUID().uuidString)")
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func mode(_ url: URL) throws -> Int {
        (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
    }

    func testAnImportedKeyIsWrittenPrivatelyAndNeverOverAnotherFile() throws {
        let key = "-----BEGIN OPENSSH PRIVATE KEY-----\nmade-up\n-----END OPENSSH PRIVATE KEY-----"
        let first = try MacConfig.writeKey(key, name: "id_ed25519", in: folder)
        XCTAssertEqual(first, "\(folder.path)/id_ed25519")
        XCTAssertEqual(try String(contentsOfFile: first, encoding: .utf8), key + "\n")
        XCTAssertEqual(try mode(URL(fileURLWithPath: first)), 0o600)
        XCTAssertEqual(try mode(folder), 0o700)

        XCTAssertEqual(try MacConfig.writeKey(key, name: "id_ed25519", in: folder), first, "the same key is reused")
        let other = try MacConfig.writeKey(key.replacingOccurrences(of: "made-up", with: "another"), name: "id_ed25519", in: folder)
        XCTAssertEqual(other, "\(folder.path)/id_ed25519-2", "a different key never replaces the file")
    }

    func testKeyNamesCannotLeaveTheFolder() throws {
        let path = try MacConfig.writeKey("k", name: "../../.bashrc", in: folder)
        XCTAssertEqual(URL(fileURLWithPath: path).deletingLastPathComponent().standardizedFileURL, folder.standardizedFileURL)
        XCTAssertEqual(URL(fileURLWithPath: path).lastPathComponent, "bashrc")
        XCTAssertEqual(URL(fileURLWithPath: try MacConfig.writeKey("k2", name: "...", in: folder)).lastPathComponent, "key")
    }

    func testEveryMacPreferenceIsInTheCatalogWithItsType() throws {
        let prefs = MacConfig.preferences()
        let known = Dictionary(uniqueKeysWithValues: ConfigPreference.all.map { ($0.id, $0) })
        for (id, value) in prefs {
            XCTAssertNotNil(known[id]?.accept(value), "\(id) = \(value) is not a valid catalog preference")
        }
        // The catalog's Mac column names exactly these.
        let catalog = try JSONValue.parse(Data(contentsOf: specDir.appendingPathComponent("config-transfer.json")))
        let mac = Set(catalog["settings"]!.array!.filter {
            $0["part"]?.string == "preferences" && $0["keys"]?["mac"]?.string != nil
        }.map { $0["id"]!.string! })
        XCTAssertEqual(Set(prefs.keys), mac)
    }

    /// Every part of a real export draws as a QR code that macOS's own detector reads back exactly, at a size a phone can
    /// scan from a laptop screen.
    func testQRCodesReadBackExactly() throws {
        var doc = ConfigDocument()
        doc.servers = (1...12).map { ConfigServer(id: UUID().uuidString, name: "server \($0)", host: "host\($0).tail1234.ts.net", user: "andy") }
        doc.hostKeys = (1...12).map { ConfigHostKey(host: "host\($0).tail1234.ts.net", port: 22, type: "ssh-ed25519",
                                                     key: Data((0..<51).map { _ in UInt8.random(in: 0...255) }).base64EncodedString()) }
        let (_, parts) = try ConfigTransfer.qrExport(doc, crypto: MacConfig.crypto)
        XCTAssertGreaterThan(parts.count, 1)
        let detector = try XCTUnwrap(CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh]))
        for part in parts {
            let image = try XCTUnwrap(QRImage.make(part))
            XCTAssertLessThanOrEqual(image.width, 109, "QR version 23 or lower (\(image.width) modules with the quiet zone)")
            // Scale it up with a white border, as on screen, then read it.
            let scaled = CIImage(cgImage: image).samplingNearest().transformed(by: CGAffineTransform(scaleX: 6, y: 6))
            let framed = scaled.composited(over: CIImage(color: .white).cropped(to: scaled.extent.insetBy(dx: -40, dy: -40)))
            let read = detector.features(in: framed).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
            XCTAssertEqual(read, [part])
        }
        print("QR: \(parts.count) parts, \(QRImage.make(parts[0])!.width) px wide")
    }

    func testAPlainFileDoesNotTrustHostKeysByDefault() {
        XCTAssertFalse(MacConfig.Source.plainFile.trustsHostKeysByDefault)
        XCTAssertTrue(MacConfig.Source.encryptedFile.trustsHostKeysByDefault)
        XCTAssertTrue(MacConfig.Source.qr.trustsHostKeysByDefault)
    }
}

/// spec/ from this file's location (<root>/apple/Apps/RackoonMac/Tests/RackoonMacTests/).
private let specDir: URL = {
    var url = URL(fileURLWithPath: #filePath)
    for _ in 0..<6 { url.deleteLastPathComponent() }
    return url.appendingPathComponent("spec")
}()
