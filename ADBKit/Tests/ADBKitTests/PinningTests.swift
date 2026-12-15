import Foundation
import XCTest
@testable import ADBKit

final class PinningTests: XCTestCase {
    func testFingerprintHexMatchesSHA256() {
        XCTAssertEqual(
            ADBCertificatePin.hexSHA256(Data("abc".utf8)),
            "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        )
    }

    func testPinnedHostNormalization() {
        XCTAssertEqual(ADBServerIdentityStore.normalizedHost("192.168.1.2%en0"), "192.168.1.2")
        XCTAssertEqual(ADBServerIdentityStore.normalizedHost("  ADB-Local "), "adb-local")
    }

    func testPeerInfoParsingDoesNotExposePairingCertificatePin() throws {
        var data = Data(count: 8192)
        data[0] = 1
        let guid = Array("device-guid".utf8)
        data.replaceSubrange(1..<(1 + guid.count), with: guid)
        let peer = try ADBPairing.parsePeerInfo(data)
        XCTAssertEqual(peer.name, "Android Device")
        XCTAssertEqual(peer.guid, "device-guid")
    }

    func testMismatchMessageIsActionable() {
        XCTAssertEqual(
            ADBError.serverCertificateMismatch.errorDescription,
            "设备身份变化，请重新配对"
        )
    }
}
