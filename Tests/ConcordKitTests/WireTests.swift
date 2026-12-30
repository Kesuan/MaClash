import XCTest
import Darwin
@testable import ConcordKit

final class WireTests: XCTestCase {
    private func socketPair() -> (WireConnection, WireConnection) {
        var fds: [Int32] = [0, 0]
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds), 0)
        return (WireConnection(fileDescriptor: fds[0]), WireConnection(fileDescriptor: fds[1]))
    }

    func testFrameRoundTrip() throws {
        let (a, b) = socketPair()
        let payload = Data("hello, concord".utf8)
        try a.writeFrame(payload)
        let received = try b.readFrame(timeoutMs: 1000)
        XCTAssertEqual(received, payload)
        a.close(); b.close()
    }

    func testReadTimeout() {
        let (a, b) = socketPair()
        XCTAssertThrowsError(try a.readFrame(timeoutMs: 20)) { error in
            if case WireError.timeout = error { return }
            XCTFail("unexpected error: \(error)")
        }
        a.close(); b.close()
    }

    func testHandshakeRoundTrip() throws {
        let token = SessionToken.generate()
        XCTAssertTrue(SessionToken.isValid(token))
        XCTAssertEqual(token.count, 32)

        let (initiatorSide, responderSide) = socketPair()
        let done = expectation(description: "initiator done")
        DispatchQueue.global().async {
            do {
                try ConcordHandshake.initiate(on: initiatorSide, token: token)
                done.fulfill()
            } catch {
                XCTFail("initiate: \(error)")
            }
        }
        try ConcordHandshake.respond(on: responderSide, token: token)
        wait(for: [done], timeout: 2)
        initiatorSide.close(); responderSide.close()
    }

    func testHandshakeRejectsWrongToken() {
        let token = SessionToken.generate()
        let wrong = SessionToken.generate()
        let (initiatorSide, responderSide) = socketPair()
        DispatchQueue.global().async { _ = try? ConcordHandshake.initiate(on: initiatorSide, token: wrong) }
        XCTAssertThrowsError(try ConcordHandshake.respond(on: responderSide, token: token, timeoutMs: 200))
        initiatorSide.close(); responderSide.close()
    }

    func testRPCRequestResponse() throws {
        let (clientSide, serverSide) = socketPair()
        DispatchQueue.global().async {
            do {
                let frame = try serverSide.readFrame(timeoutMs: 1000)
                let request = try JSONSerialization.jsonObject(with: frame) as! [String: Any]
                let id = request["id"] as! NSNumber
                let response: [String: Any] = ["jsonrpc": "2.0", "id": id, "result": ["answer": 42]]
                try serverSide.writeFrame(JSONSerialization.data(withJSONObject: response))
            } catch { XCTFail("server: \(error)") }
        }
        let client = ConcordRPCClient(connection: clientSide)
        try client.start()
        let result = try client.request("demo", ["x": 1])
        XCTAssertEqual(result["answer"] as? Int, 42)
        client.connection.close(); serverSide.close()
    }

    func testRPCErrorIsThrown() throws {
        let (clientSide, serverSide) = socketPair()
        DispatchQueue.global().async {
            do {
                let frame = try serverSide.readFrame(timeoutMs: 1000)
                let request = try JSONSerialization.jsonObject(with: frame) as! [String: Any]
                let id = request["id"] as! NSNumber
                let response: [String: Any] = [
                    "jsonrpc": "2.0", "id": id,
                    "error": ["code": -32016, "message": "nope"],
                ]
                try serverSide.writeFrame(JSONSerialization.data(withJSONObject: response))
            } catch { XCTFail("server: \(error)") }
        }
        let client = ConcordRPCClient(connection: clientSide)
        try client.start()
        XCTAssertThrowsError(try client.request("demo")) { error in
            XCTAssertTrue(error is RPCError)
        }
        client.connection.close(); serverSide.close()
    }

    func testNotificationBufferIsBounded() throws {
        let (clientSide, serverSide) = socketPair()
        let client = ConcordRPCClient(connection: clientSide, maxBufferedNotifications: 4)
        let receivedAll = expectation(description: "received 10 notifications")
        receivedAll.expectedFulfillmentCount = 10
        client.onNotification = { _ in receivedAll.fulfill() }
        try client.start()

        for i in 0..<10 {
            let note: [String: Any] = ["jsonrpc": "2.0", "method": "log", "params": ["seq": i]]
            try serverSide.writeFrame(JSONSerialization.data(withJSONObject: note))
        }
        wait(for: [receivedAll], timeout: 2)

        let buffered = client.notificationsSnapshot()
        XCTAssertEqual(buffered.count, 4)
        let seqs = buffered.compactMap { ($0["params"] as? [String: Any])?["seq"] as? Int }
        XCTAssertEqual(seqs, [6, 7, 8, 9])

        client.connection.close(); serverSide.close()
    }
}
