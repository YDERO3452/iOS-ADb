import Foundation
import XCTest
@testable import ADBKit

/// shell v2 PTY 的纯协议部分：窗口大小包格式、stdin 分帧和解析。
final class ADBPtyTests: XCTestCase {

    func testWindowSizePayloadMatchesADBDParser() {
        XCTAssertEqual(
            ShellV2Encoder.windowSizePayload(rows: 24, cols: 80),
            Data("24x80,0x0".utf8)
        )
        XCTAssertEqual(
            ShellV2Encoder.windowSizePayload(rows: 50, cols: 132, pixelWidth: 1080, pixelHeight: 1920),
            Data("50x132,1080x1920".utf8)
        )
    }

    func testWindowSizePacketHeaderIsLittleEndian() {
        let packet = ShellV2Encoder.windowSizePacket(rows: 24, cols: 80)
        let payload = Data("24x80,0x0".utf8)
        XCTAssertEqual(packet.first, ShellV2PacketID.windowSizeChange.rawValue)
        let length = Data(packet.dropFirst().prefix(4)).withUnsafeBytes {
            $0.loadUnaligned(as: UInt32.self).littleEndian
        }
        XCTAssertEqual(Int(length), payload.count)
        XCTAssertEqual(Data(packet.dropFirst(5)), payload)
    }

    func testStdinPacketAndDecoderRoundTrip() throws {
        let first = ShellV2Encoder.stdinPacket(Data("ls\r".utf8))
        let second = ShellV2Encoder.packet(id: .stdout, payload: Data("ok\n".utf8))
        let decoder = ShellV2Decoder()

        // 故意在包头中间拆开喂，确认跨消息缓存能拼回完整包
        decoder.append(first.prefix(3))
        XCTAssertTrue(try decoder.takePackets().isEmpty)
        decoder.append(Data(first.dropFirst(3)) + second)
        let packets = try decoder.takePackets()
        XCTAssertEqual(packets.count, 2)
        XCTAssertEqual(packets[0].id, .stdin)
        XCTAssertEqual(packets[0].data, Data("ls\r".utf8))
        XCTAssertEqual(packets[1].id, .stdout)
        XCTAssertEqual(packets[1].data, Data("ok\n".utf8))
    }

    func testDeviceBannerFeatureDetection() {
        let banner = "device::ro.product.model=Pixel;features=shell_v2,stat_v2,ls_v2;something=else"
        XCTAssertEqual(ADBClient.bannerFeatures(banner), ["shell_v2", "stat_v2", "ls_v2"])
        XCTAssertFalse(ADBClient.bannerFeatures("device::ro.product.model=Old").contains("shell_v2"))
    }
}
