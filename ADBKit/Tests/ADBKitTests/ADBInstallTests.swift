import Foundation
import XCTest
@testable import ADBKit

/// 多 APK 安装会话的纯逻辑：PM 输出解析和会话内 split 命名。
final class ADBInstallTests: XCTestCase {

    func testParseInstallSessionIDFromPMOutput() {
        XCTAssertEqual(
            ADBClient.parseInstallSessionID("Success: created install session [1234567]"),
            1_234_567
        )
        XCTAssertEqual(
            ADBClient.parseInstallSessionID("warning\nSuccess: created install session [42]\n"),
            42
        )
    }

    func testParseInstallSessionIDRejectsUnexpectedOutput() {
        XCTAssertNil(ADBClient.parseInstallSessionID(""))
        XCTAssertNil(ADBClient.parseInstallSessionID("Success: created install session []"))
        XCTAssertNil(ADBClient.parseInstallSessionID("Success: created install session [12x]"))
        XCTAssertNil(ADBClient.parseInstallSessionID("Failure [INSTALL_FAILED_INVALID_APK]"))
    }

    func testInstallSplitNameIsUniqueAndSanitized() {
        XCTAssertEqual(
            ADBClient.installSplitName(index: 0, fileName: "base.apk"),
            "0_base.apk"
        )
        XCTAssertEqual(
            ADBClient.installSplitName(index: 1, fileName: "split config.arm64_v8a.apk"),
            "1_split_config.arm64_v8a.apk"
        )
        XCTAssertEqual(
            ADBClient.installSplitName(index: 2, fileName: "../evil/中文.apk"),
            "2__evil___.apk"
        )
        XCTAssertEqual(
            ADBClient.installSplitName(index: 3, fileName: ""),
            "3_apk-3.apk"
        )
    }
}
