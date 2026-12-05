import Foundation
import Network

/// One message each way over a TCP connection, each with a four-byte length in front.
enum TVPairingWire {
    enum WireError: Error {
        case closed
        case tooLarge
        case timedOut
    }

    static func send(_ message: Data, on connection: NWConnection) async throws {
        guard message.count <= TVPairing.maxMessageBytes else { throw WireError.tooLarge }
        var framed = withUnsafeBytes(of: UInt32(message.count).bigEndian) { Data($0) }
        framed.append(message)
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            connection.send(content: framed, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    static func receive(on connection: NWConnection) async throws -> Data {
        let header = try await receive(exactly: 4, on: connection)
        let length = header.reduce(0) { ($0 << 8) | Int($1) }
        guard length <= TVPairing.maxMessageBytes else { throw WireError.tooLarge }
        return length == 0 ? Data() : try await receive(exactly: length, on: connection)
    }

    private static func receive(exactly count: Int, on connection: NWConnection) async throws -> Data {
        var buffer = Data()
        while buffer.count < count {
            let chunk: Data = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: count - buffer.count) { data, _, isComplete, error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else if let data, !data.isEmpty {
                        continuation.resume(returning: data)
                    } else if isComplete {
                        continuation.resume(throwing: WireError.closed)
                    } else {
                        continuation.resume(returning: Data())
                    }
                }
            }
            buffer.append(chunk)
        }
        return buffer
    }

    /// Runs `operation`, or after `seconds` cancels the connection, which ends whatever it was
    /// waiting for, and throws `timedOut`.
    static func withTimeout<T: Sendable>(
        _ seconds: Double,
        cancelling connection: NWConnection,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                connection.cancel()
                throw WireError.timedOut
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw WireError.timedOut }
            return result
        }
    }
}

/// Lets exactly one of several callbacks resume a continuation.
final class ResumeOnce: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
