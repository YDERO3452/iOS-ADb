import XCTest
@testable import ADBKit

/// 锁住传输层命令常量的线上取值。这些数字是 ADB 协议的一部分，
/// 写成字面量是为了避免"常量改错、测试跟着一起错"。
final class ADBCommandTests: XCTestCase {

    func testRawValuesMatchProtocolConstants() {
        XCTAssertEqual(ADBCommand.connect.rawValue, 0x4e58_4e43)
        XCTAssertEqual(ADBCommand.auth.rawValue, 0x4854_5541)
        XCTAssertEqual(ADBCommand.open.rawValue, 0x4e45_504f)
        XCTAssertEqual(ADBCommand.ready.rawValue, 0x5941_4b4f)
        XCTAssertEqual(ADBCommand.close.rawValue, 0x4553_4c43)
        XCTAssertEqual(ADBCommand.write.rawValue, 0x4554_5257)
        XCTAssertEqual(ADBCommand.stls.rawValue, 0x534c_5453)
    }

    func testRawValuesReadAsFourCCOnTheWire() {
        let table: [(ADBCommand, String)] = [
            (.connect, "CNXN"),
            (.auth, "AUTH"),
            (.open, "OPEN"),
            (.ready, "OKAY"),
            (.close, "CLSE"),
            (.write, "WRTE"),
            (.stls, "STLS"),
        ]

        for (command, expected) in table {
            let bytes = withUnsafeBytes(of: command.rawValue.littleEndian) { Array($0) }
            XCTAssertEqual(
                String(decoding: bytes, as: UTF8.self), expected,
                "\(command) 在线路上必须是 \(expected)"
            )
        }
    }

    func testDecodingFromRawValue() {
        XCTAssertEqual(ADBCommand(rawValue: 0x4e58_4e43), .connect)
        XCTAssertEqual(ADBCommand(rawValue: 0x534c_5453), .stls)
        XCTAssertNil(ADBCommand(rawValue: 0x0000_0000))
    }

    func testMagicIsBitwiseComplement() {
        let commands: [ADBCommand] = [.connect, .auth, .open, .ready, .close, .write, .stls]
        for command in commands {
            XCTAssertEqual(command.rawValue ^ command.magic, 0xFFFF_FFFF)
        }
    }
}
