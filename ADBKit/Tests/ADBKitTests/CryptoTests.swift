import Foundation
import XCTest
@testable import ADBKit

/// 手写曲线/配对代码之前没有任何测试。这里先锁住最容易悄悄改坏的纯逻辑：
/// 基点编解码、add 与 doubled 一致、子群阶、非规范 y 拒绝、GCM 序号与配对码归一。
final class CryptoTests: XCTestCase {

    private let groupOrder: [UInt8] = [
        0xed, 0xd3, 0xf5, 0x5c, 0x1a, 0x63, 0x12, 0x58,
        0xd6, 0x9c, 0xf7, 0xa2, 0xde, 0xf9, 0xde, 0x14,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x10,
    ]

    func testBasepointRoundTripsThroughCompressedEncoding() {
        let encoded = EdPoint.B.encode()
        XCTAssertEqual(encoded[0], 0x58)
        XCTAssertEqual(encoded[31], 0x66)

        let decoded = EdPoint.decode(encoded)
        XCTAssertNotNil(decoded)
        XCTAssertEqual(decoded?.encode(), encoded)
    }

    func testAddAndDoubleAgree() {
        let doubled = EdPoint.B.doubled().encode()
        let added = EdPoint.B.add(EdPoint.B).encode()
        XCTAssertEqual(doubled, added)
    }

    func testGroupOrderTimesBasepointIsIdentity() {
        XCTAssertTrue(EdPoint.B.scalarMult(groupOrder).isIdentity)
    }

    func testDecodeRejectsNonCanonicalY() {
        // p = 2^255 - 19 的小端编码；y == p 不符合 RFC 8032
        var p = [UInt8](repeating: 0xFF, count: 32)
        p[0] = 0xED
        p[31] = 0x7F
        XCTAssertNil(EdPoint.decode(p))
    }

    func testReduceModLReducesGroupOrderToZero() {
        XCTAssertEqual(SPAKE2Client.reduceModL(groupOrder),
                       [UInt8](repeating: 0, count: 32))
    }

    func testPairingBoxRoundTripsEmptyAndNonEmpty() throws {
        let box = PairingAuthEncryptor(keyMaterial: Data(repeating: 7, count: 32))
        XCTAssertEqual(try box.decrypt(box.encrypt(Data())), Data())

        let payload = Data("peer info".utf8)
        XCTAssertEqual(try box.decrypt(box.encrypt(payload)), payload)
    }

    func testFailedDecryptDoesNotConsumeSequenceNumber() throws {
        let box = PairingAuthEncryptor(keyMaterial: Data(repeating: 9, count: 32))
        let valid = try box.encrypt(Data("hello".utf8))
        var tampered = valid
        tampered[tampered.count - 1] ^= 0xFF

        XCTAssertThrowsError(try box.decrypt(tampered))
        // 认证失败不能推进序号，否则同一帧重试永远解不开
        XCTAssertEqual(try box.decrypt(valid), Data("hello".utf8))
    }

    func testPairingCodeNormalization() throws {
        XCTAssertEqual(try ADBPairing.normalizedPairingCode("123456"), "123456")
        XCTAssertEqual(try ADBPairing.normalizedPairingCode(" 123456 "), "123456")
        // 阿拉伯-印度数字
        XCTAssertEqual(try ADBPairing.normalizedPairingCode("١٢٣٤٥٦"), "123456")
        XCTAssertThrowsError(try ADBPairing.normalizedPairingCode("12345"))
        XCTAssertThrowsError(try ADBPairing.normalizedPairingCode("12345a"))
    }

    func testQRCodeParsingHandlesEscapes() {
        let parsed = ADBPairing.parseQRCode("WIFI:T:ADB;S:adb-abc\\;def;P:pw;;")
        XCTAssertEqual(parsed?.serviceName, "adb-abc;def")
        XCTAssertEqual(parsed?.password, "pw")
        XCTAssertNil(ADBPairing.parseQRCode("WIFI:T:WPA;S:x;P:y;;"))
    }
}
