import XCTest
@testable import ADBKit

/// 覆盖 ADB 传输帧的字节布局。
///
/// 这些断言直接对着协议常量写死数字，而不是复用被测代码自己的常量 —— 否则代码
/// 改错时两边一起错，测试永远通过。
final class ADBMessageTests: XCTestCase {

    func testHeaderIsTwentyFourBytesAndPayloadFollows() {
        let payload = Data([0x01, 0x02, 0x03])
        let message = ADBMessage(command: .write, arg0: 7, arg1: 9, data: payload)

        XCTAssertEqual(message.headerBytes.count, 24)
        XCTAssertEqual(message.serialized.count, 24 + payload.count)
        XCTAssertEqual(Array(message.serialized.suffix(3)), [0x01, 0x02, 0x03])
    }

    func testHeaderIsLittleEndianInProtocolOrder() {
        // CNXN 头：command, arg0(version), arg1(maxPayload)，各自 4 字节小端。
        let message = ADBMessage(
            command: .connect,
            arg0: ADBMessage.version,
            arg1: ADBMessage.maxPayload,
            data: Data()
        )

        XCTAssertEqual(Array(message.serialized.prefix(12)), [
            0x43, 0x4e, 0x58, 0x4e,   // "CNXN"
            0x00, 0x00, 0x00, 0x01,   // version 0x01000000
            0x00, 0x00, 0x10, 0x00,   // 1 MiB
        ])
    }

    func testParseHeaderRoundTripsSerializedFrame() {
        let message = ADBMessage(
            command: .open,
            arg0: 0x1122_3344,
            arg1: 0x5566_7788,
            data: Data("shell,v2,raw:ls".utf8)
        )

        guard let header = ADBMessage.parseHeader(from: message.serialized) else {
            return XCTFail("24 字节的帧必须能解析出头")
        }

        XCTAssertEqual(header.command, message.command)
        XCTAssertEqual(header.arg0, message.arg0)
        XCTAssertEqual(header.arg1, message.arg1)
        XCTAssertEqual(header.dataLength, UInt32("shell,v2,raw:ls".utf8.count))
        XCTAssertEqual(header.magic, message.magic)
    }

    func testParseHeaderRejectsShortBuffer() {
        XCTAssertNil(ADBMessage.parseHeader(from: Data(repeating: 0, count: 23)))
        XCTAssertNotNil(ADBMessage.parseHeader(from: Data(repeating: 0, count: 24)))
    }

    func testMagicIsOnesComplementOfCommand() {
        let commands: [ADBCommand] = [.connect, .auth, .open, .ready, .close, .write, .stls]
        for command in commands {
            let message = ADBMessage(command: command, arg0: 0, arg1: 0)
            XCTAssertEqual(
                message.command ^ message.magic, 0xFFFF_FFFF,
                "magic 必须是 command 的按位取反：\(command)"
            )
            XCTAssertTrue(message.isValid)
        }
    }

    func testCorruptedMagicIsRejected() {
        let original = ADBMessage(command: .open, arg0: 1, arg1: 0)
        var bytes = original.serialized
        bytes[20] ^= 0xFF   // 破坏 magic 的最低字节

        guard let header = ADBMessage.parseHeader(from: bytes) else {
            return XCTFail("头部仍然完整，只是内容被改过")
        }

        let rebuilt = ADBMessage(
            command: header.command,
            arg0: header.arg0,
            arg1: header.arg1,
            dataLength: header.dataLength,
            dataCRC32: header.dataCRC32,
            magic: header.magic,
            data: Data()
        )
        XCTAssertFalse(rebuilt.isValid, "magic 不匹配的帧必须被判为无效")
    }

    func testChecksumSumsPayloadBytes() {
        XCTAssertEqual(ADBMessage.checksum(Data()), 0)
        XCTAssertEqual(ADBMessage.checksum(Data([0x01, 0x02, 0x03])), 6)
        XCTAssertEqual(ADBMessage.checksum(Data([0xFF, 0x02])), 257)
        XCTAssertEqual(ADBMessage.checksum(Data([0xFF, 0xFF, 0xFF, 0xFF])), 1020)
    }

    func testConnectBannerIsNulTerminated() {
        let message = ADBMessage.connectMessage()
        XCTAssertEqual(message.commandType, .connect)
        XCTAssertEqual(message.data.last, 0, "banner 必须以 NUL 结尾")

        let banner = String(decoding: message.data.dropLast(), as: UTF8.self)
        XCTAssertTrue(banner.hasPrefix("host::"))
        XCTAssertTrue(banner.contains("features="))
    }

    func testConnectBannerIsCustomisable() {
        let message = ADBMessage.connectMessage(banner: "host::features=shell_v2")
        let banner = String(decoding: message.data.dropLast(), as: UTF8.self)
        XCTAssertEqual(banner, "host::features=shell_v2")
    }

    func testOpenDestinationIsNulTerminated() {
        let message = ADBMessage.openMessage(localId: 42, destination: "shell,v2,raw:ls -la")
        XCTAssertEqual(message.commandType, .open)
        XCTAssertEqual(message.arg0, 42)
        XCTAssertEqual(message.data.last, 0)
        XCTAssertEqual(message.dataString, "shell,v2,raw:ls -la\u{0}")
    }

    func testAuthPublicKeyKeepsExactlyOneTrailingNul() {
        let withoutNul = Data([0x01, 0x02])
        XCTAssertEqual(ADBMessage.authRSAPublicKey(withoutNul).data, Data([0x01, 0x02, 0x00]))

        let withNul = Data([0x01, 0x02, 0x00])
        XCTAssertEqual(ADBMessage.authRSAPublicKey(withNul).data, withNul)
    }

    func testAuthMessagesCarryTheRightAuthType() {
        XCTAssertEqual(ADBMessage.authSignature(Data([0xAA])).arg0, 2)
        XCTAssertEqual(ADBMessage.authRSAPublicKey(Data([0xAA])).arg0, 3)
    }

    func testControlMessagesCarryNoPayload() {
        let ready = ADBMessage.readyMessage(localId: 1, remoteId: 2)
        XCTAssertEqual(ready.dataLength, 0)
        XCTAssertEqual(ready.data.count, 0)
        XCTAssertEqual(ready.arg0, 1)
        XCTAssertEqual(ready.arg1, 2)

        let close = ADBMessage.closeMessage(localId: 3, remoteId: 4)
        XCTAssertEqual(close.data.count, 0)
        XCTAssertEqual(close.commandType, .close)
    }

    func testStlsMessageAdvertisesStlsVersion() {
        let message = ADBMessage.stlsMessage()
        XCTAssertEqual(message.commandType, .stls)
        XCTAssertEqual(message.arg0, 0x0100_0000)
        XCTAssertEqual(message.data.count, 0)
    }
}
