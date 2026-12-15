import Foundation
import XCTest
@testable import ADBKit

private actor ProtocolTestTransport: ADBClientTransport {
    private var responses: [ADBMessage]
    private var sent: [ADBMessage] = []

    init(responses: [ADBMessage] = []) {
        self.responses = responses
    }

    nonisolated var isConnected: Bool { true }
    nonisolated func disconnect() {}
    func connect(host: String, port: UInt16, timeout: TimeInterval) async throws {}
    func upgradeToTLS() async throws {}

    func sendMessage(_ message: ADBMessage) async throws {
        sent.append(message)
    }

    func receiveMessage(timeout: TimeInterval?) async throws -> ADBMessage {
        guard !responses.isEmpty else { throw ADBError.connectionClosed }
        return responses.removeFirst()
    }

    func sentMessages() -> [ADBMessage] { sent }
}

private struct ProtocolTestIdentity: ADBSigningIdentity {
    var keyOrigin: String { "test" }
    func publicKeyFingerprint() -> String { "test" }
    func sign(token: Data) throws -> Data { token }
    func adbPublicKey() throws -> Data { Data("test-key".utf8) }
}

final class ADBProtocolTests: XCTestCase {
    private func token() -> ADBMessage {
        ADBMessage(command: .auth, arg0: ADBAuthType.token.rawValue, arg1: 0, data: Data(repeating: 1, count: 20))
    }

    func testSignatureAcceptedWithoutSendingPublicKey() async throws {
        let response = ADBMessage(command: .connect, arg0: ADBMessage.version, arg1: 1024)
        let transport = ProtocolTestTransport(responses: [token(), response])
        let client = ADBClient(transport: transport, identity: ProtocolTestIdentity())

        try await client.connect(host: "test")

        let sent = await transport.sentMessages()
        XCTAssertEqual(sent.map(\.commandType), [.connect, .auth])
        XCTAssertEqual(sent.last?.arg0, ADBAuthType.signature.rawValue)
        XCTAssertEqual(client.maxData, 1024)
    }

    func testPublicKeySentAfterSecondTokenChallenge() async throws {
        let transport = ProtocolTestTransport(responses: [token(), token(), .connectMessage()])
        let client = ADBClient(transport: transport, identity: ProtocolTestIdentity())

        try await client.connect(host: "test")

        let sent = await transport.sentMessages()
        XCTAssertEqual(sent.map(\.commandType), [.connect, .auth, .auth])
        XCTAssertEqual(sent.last?.arg0, ADBAuthType.rsaPublic.rawValue)
        XCTAssertEqual(sent.last?.data, Data("test-key\0".utf8))
    }

    func testUnexpectedSignatureResponsesNeverSendPublicKey() async throws {
        let responses: [ADBMessage] = [
            .closeMessage(localId: 1, remoteId: 0),
            .readyMessage(localId: 1, remoteId: 0),
            .writeMessage(localId: 1, remoteId: 0, data: Data()),
            .stlsMessage(),
            .authSignature(Data()),
            .authRSAPublicKey(Data()),
            ADBMessage(command: .auth, arg0: 99, arg1: 0),
        ]

        for response in responses {
            let transport = ProtocolTestTransport(responses: [token(), response])
            let client = ADBClient(transport: transport, identity: ProtocolTestIdentity())
            do {
                try await client.connect(host: "test")
                XCTFail("Unexpected response must fail authentication")
            } catch ADBError.protocolError {
            }
            let sent = await transport.sentMessages()
            XCTAssertEqual(sent.count, 2)
            XCTAssertEqual(sent.last?.arg0, ADBAuthType.signature.rawValue)
        }
    }

    func testUnexpectedInitialAuthSubtypeNeverSendsSignature() async throws {
        let transport = ProtocolTestTransport(responses: [.authRSAPublicKey(Data())])
        let client = ADBClient(transport: transport, identity: ProtocolTestIdentity())

        do {
            try await client.connect(host: "test")
            XCTFail("Unexpected initial AUTH subtype must fail")
        } catch ADBError.protocolError {
        }
        let sent = await transport.sentMessages()
        XCTAssertEqual(sent.map(\.commandType), [.connect])
    }

    func testWritesRespectNegotiatedAndLocalPayloadLimits() async throws {
        let cases: [(limit: UInt32, data: Data, sizes: [Int])] = [
            (4, Data(0..<10), [4, 4, 2]),
            (4, Data(0..<8), [4, 4]),
            (4, Data([42]), [1]),
            (1, Data([1, 2, 3]), [1, 1, 1]),
            (4, Data(), [0]),
            (4, Data(0..<12).dropFirst(2), [4, 4, 2]),
            (UInt32.max, Data(repeating: 42, count: Int(ADBMessage.maxPayload) + 1),
             [Int(ADBMessage.maxPayload), 1]),
        ]

        for testCase in cases {
            let transport = ProtocolTestTransport()
            let stream = ADBStream(
                localId: 1, remoteId: 2, transport: transport,
                router: ADBMessageRouter(transport: transport), inbox: ADBStreamInbox(),
                maxData: testCase.limit
            )

            try await stream.write(testCase.data)

            let sent = await transport.sentMessages()
            XCTAssertEqual(sent.map { $0.data.count }, testCase.sizes)
            XCTAssertTrue(sent.allSatisfy { $0.commandType == .write && $0.arg0 == 1 && $0.arg1 == 2 })
            XCTAssertEqual(sent.reduce(into: Data()) { $0.append($1.data) }, testCase.data)
            try await stream.close()
        }
    }

    func testZeroPayloadLimitRejectsWrite() async throws {
        let transport = ProtocolTestTransport()
        let stream = ADBStream(
            localId: 1, remoteId: 2, transport: transport,
            router: ADBMessageRouter(transport: transport), inbox: ADBStreamInbox(), maxData: 0
        )

        do {
            try await stream.write(Data([1]))
            XCTFail("Zero negotiated maxData must fail")
        } catch ADBError.protocolError {
        }
        let sent = await transport.sentMessages()
        XCTAssertTrue(sent.isEmpty)
        try await stream.close()
    }

    func testPeerInfoParsing() throws {
        var data = Data(count: 8192)
        data[0] = 1
        let guid = Array("device-guid".utf8)
        data.replaceSubrange(1..<(1 + guid.count), with: guid)
        let peer = try ADBPairing.parsePeerInfo(data)
        XCTAssertEqual(peer.name, "Android Device")
        XCTAssertEqual(peer.guid, "device-guid")
    }
}
