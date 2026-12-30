import Foundation
import CryptoKit
import Security

public enum SessionToken {
    public static let length = 32

    /// 32 lowercase hex digits: 128 bits of randomness.
    public static func generate() -> String {
        randomBytes(16).map { String(format: "%02x", $0) }.joined()
    }

    public static func isValid(_ token: String) -> Bool {
        guard token.utf8.count == length else { return false }
        return token.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }
}

public func randomBytes(_ count: Int) -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
    if status != errSecSuccess { // Fall back to the system RNG; practically unreachable.
        var generator = SystemRandomNumberGenerator()
        bytes = (0..<count).map { _ in UInt8.random(in: 0...255, using: &generator) }
    }
    return Data(bytes)
}

public enum ConcordHandshake {
    private static let label = Data("concord-ipc/1".utf8)
    private static let nonceLength = 16
    private static let proofLength = 32

    private static func proof(token: String, role: UInt8, initiator: Data, responder: Data) -> Data {
        var message = label
        message.append(role)
        message.append(initiator)
        message.append(responder)
        let key = SymmetricKey(data: Data(token.utf8))
        return Data(HMAC<SHA256>.authenticationCode(for: message, using: key))
    }

    private static func equal(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        var difference: UInt8 = 0
        for i in 0..<a.count { difference |= a[i] ^ b[i] }
        return difference == 0
    }

    /// Host side: the core dialled us. It speaks first: framed 16B nonce, then its proof.
    public static func respond(on connection: WireConnection, token: String, timeoutMs: Int = 5_000) throws {
        guard SessionToken.isValid(token) else { throw WireError.handshake("invalid session token") }
        let initiatorNonce = try connection.readFrame(timeoutMs: timeoutMs)
        guard initiatorNonce.count == nonceLength else {
            throw WireError.handshake("initiator nonce is \(initiatorNonce.count) bytes")
        }
        let responderNonce = randomBytes(nonceLength)
        let responderProof = proof(token: token, role: 2, initiator: initiatorNonce, responder: responderNonce)
        try connection.writeFrame(responderNonce + responderProof)
        let initiatorProof = try connection.readFrame(timeoutMs: timeoutMs)
        guard initiatorProof.count == proofLength else {
            throw WireError.handshake("initiator proof is \(initiatorProof.count) bytes")
        }
        let expected = proof(token: token, role: 1, initiator: initiatorNonce, responder: responderNonce)
        guard equal(initiatorProof, expected) else {
            throw WireError.handshake("bad initiator proof")
        }
    }

    /// Core side, only used by the unit tests (the core is the real initiator in production).
    public static func initiate(on connection: WireConnection, token: String, timeoutMs: Int = 5_000) throws {
        guard SessionToken.isValid(token) else { throw WireError.handshake("invalid session token") }
        let initiatorNonce = randomBytes(nonceLength)
        try connection.writeFrame(initiatorNonce)
        let reply = try connection.readFrame(timeoutMs: timeoutMs)
        guard reply.count == nonceLength + proofLength else {
            throw WireError.handshake("reply is \(reply.count) bytes")
        }
        let responderNonce = reply.prefix(nonceLength)
        let responderProof = reply.suffix(proofLength)
        let expected = proof(token: token, role: 2, initiator: initiatorNonce, responder: Data(responderNonce))
        guard equal(Data(responderProof), expected) else {
            throw WireError.handshake("bad responder proof")
        }
        let initiatorProof = proof(token: token, role: 1, initiator: initiatorNonce, responder: Data(responderNonce))
        try connection.writeFrame(initiatorProof)
    }
}
