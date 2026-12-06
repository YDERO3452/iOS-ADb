import XCTest
@testable import ADBKit

/// `ADBStreamInbox` 是消费者与设备端之间的缓冲。除了先进先出，还要保证
/// 消费方停摆时不会无界吃内存 —— 那是会被系统直接杀掉的故障。
final class ADBStreamInboxTests: XCTestCase {

    func testDeliversMessagesInOrder() async throws {
        let inbox = ADBStreamInbox()
        for index in 0..<4 {
            await inbox.push(ADBMessage(command: .write, arg0: UInt32(index), arg1: 0, data: Data([UInt8(index)])))
        }

        for index in 0..<4 {
            let message = try await inbox.next()
            XCTAssertEqual(message.arg0, UInt32(index))
            XCTAssertEqual(message.data, Data([UInt8(index)]))
        }
    }

    func testFinishedStreamSurfacesErrorAfterDrainingQueue() async throws {
        let inbox = ADBStreamInbox()
        await inbox.push(ADBMessage(command: .write, arg0: 1, arg1: 0, data: Data([0xAB])))
        await inbox.finish(throwing: ADBError.connectionClosed)

        let queued = try await inbox.next()
        XCTAssertEqual(queued.data, Data([0xAB]))

        do {
            _ = try await inbox.next()
            XCTFail("队列取空之后必须抛出终止错误")
        } catch {
            XCTAssertTrue(error is ADBError)
        }
    }

    func testStalledConsumerStopsBufferingAtTheLimit() async {
        let inbox = ADBStreamInbox()
        let message = ADBMessage(command: .write, arg0: 1, arg1: 0, data: Data([0x00]))

        // 模拟消费方消失、设备端继续推送。
        for _ in 0..<(ADBStreamInbox.maximumQueuedMessages + 64) {
            await inbox.push(message)
        }

        var drained = 0
        do {
            for _ in 0..<(ADBStreamInbox.maximumQueuedMessages + 128) {
                _ = try await inbox.next()
                drained += 1
            }
            XCTFail("超过上限后必须终止流，而不是无限缓存")
        } catch {
            XCTAssertEqual(
                drained, ADBStreamInbox.maximumQueuedMessages,
                "上限内的消息应当保留，超出的部分以错误结束"
            )
        }
    }

    func testLargePayloadTripsByteLimitBeforeMessageLimit() async {
        let inbox = ADBStreamInbox()
        let chunk = Data(repeating: 0x5A, count: 1024 * 1024)   // 1 MiB
        let message = ADBMessage(command: .write, arg0: 1, arg1: 0, data: chunk)

        // 16 MiB 字节上限比 4096 条消息上限先到。
        for _ in 0..<24 {
            await inbox.push(message)
        }

        var drained = 0
        do {
            for _ in 0..<64 {
                _ = try await inbox.next()
                drained += 1
            }
            XCTFail("字节数超过上限后必须终止流")
        } catch {
            XCTAssertEqual(
                drained, ADBStreamInbox.maximumQueuedBytes / chunk.count,
                "字节上限内应保留 \(ADBStreamInbox.maximumQueuedBytes / chunk.count) 条"
            )
        }
    }
}
