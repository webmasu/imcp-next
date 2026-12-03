import CryptoKit
import Darwin
import Foundation

struct LocalScriptError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

enum LocalScript {
    /// The folder of installed scripts. The App Sandbox lets the app read it but not write to it.
    static func directory() throws -> URL {
        try FileManager.default.url(
            for: .applicationScriptsDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: false
        )
    }

    /// The names in `expected` whose file in `directory` is missing or has another SHA-256.
    ///
    /// `expected` maps file names to lowercase hexadecimal SHA-256 digests.
    static func changedFiles(_ expected: [String: String], in directory: URL) -> [String] {
        expected.keys.sorted().filter { name in
            guard let data = try? Data(contentsOf: directory.appendingPathComponent(name)) else { return true }
            return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() != expected[name]
        }
    }

    static func call(_ name: String, arguments: [String] = [], request: Value) async throws -> Value {
        let url = try directory().appendingPathComponent(name)
        guard FileManager.default.isExecutableFile(atPath: url.path) else {
            throw LocalScriptError(
                message: "Install \(name) in the app’s Application Scripts folder. See the fork’s README."
            )
        }

        var data = try JSONEncoder().encode(request)
        data.append(10)
        guard data.count <= 65536 else { throw LocalScriptError(message: "Request exceeds 64 KiB.") }
        let output = try await Self.run(url, arguments: arguments, input: data)
        let reply = try JSONDecoder().decode([String: Value].self, from: output)
        if let error = reply["error"] {
            if let fields = error.objectValue, fields.count == 1, let message = fields["message"]?.stringValue {
                throw LocalScriptError(message: message)
            }
            throw LocalScriptError(message: String(decoding: try JSONEncoder().encode(error), as: UTF8.self))
        }
        guard let result = reply["result"] else { throw LocalScriptError(message: "Missing script result.") }
        return result
    }

    private static func run(_ url: URL, arguments: [String], input data: Data) async throws -> Data {
        let task = try NSUserUnixTask(url: url)
        let input = Pipe()
        let output = Pipe()
        task.standardInput = input.fileHandleForReading
        task.standardOutput = output.fileHandleForWriting
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)

        // Drain while the script runs. A single history response can exceed a pipe buffer.
        let reader = Task { try await readToEnd(output.fileHandleForReading) }
        let writer = Task {
            defer { try? input.fileHandleForWriting.close() }
            try await write(data, to: input.fileHandleForWriting)
        }
        do {
            try await task.execute(withArguments: arguments)
        } catch {
            try? input.fileHandleForReading.close()
            try? output.fileHandleForWriting.close()
            throw error
        }
        try? input.fileHandleForReading.close()
        try? output.fileHandleForWriting.close()
        try await writer.value
        return try await reader.value
    }

    /// The queue for pipe I/O. Waiting for a slow script holds no thread,
    /// so many parallel calls cannot exhaust Swift's cooperative thread pool.
    private static let ioQueue = DispatchQueue(label: "io.webmasu.iMCP.LocalScript")

    /// State that the channel's handlers share. They all run on `ioQueue`.
    private final class Transfer: @unchecked Sendable {
        var data = Data()
        var error: Int32 = 0

        func finish<T>(_ continuation: CheckedContinuation<T, Error>, returning value: @autoclosure () -> T) {
            if error == 0 {
                continuation.resume(returning: value())
            } else {
                continuation.resume(throwing: POSIXError(POSIXErrorCode(rawValue: error) ?? .EIO))
            }
        }
    }

    /// Reads until end of file. The handle stays open until the caller closes it.
    static func readToEnd(_ handle: FileHandle) async throws -> Data {
        let transfer = Transfer()
        return try await withCheckedThrowingContinuation { continuation in
            // The cleanup handler runs once the channel has stopped using the descriptor.
            let channel = DispatchIO(type: .stream, fileDescriptor: handle.fileDescriptor, queue: ioQueue) { error in
                if transfer.error == 0 { transfer.error = error }
                transfer.finish(continuation, returning: transfer.data)
            }
            channel.read(offset: 0, length: Int.max, queue: ioQueue) { done, chunk, error in
                if let chunk { transfer.data.append(contentsOf: chunk) }
                if done {
                    transfer.error = error
                    channel.close()
                }
            }
        }
    }

    /// Writes all of `data`. The handle stays open until the caller closes it.
    static func write(_ data: Data, to handle: FileHandle) async throws {
        let transfer = Transfer()
        let payload = data.withUnsafeBytes { DispatchData(bytes: $0) }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let channel = DispatchIO(type: .stream, fileDescriptor: handle.fileDescriptor, queue: ioQueue) { error in
                if transfer.error == 0 { transfer.error = error }
                transfer.finish(continuation, returning: ())
            }
            channel.write(offset: 0, data: payload, queue: ioQueue) { done, _, error in
                if done {
                    transfer.error = error
                    channel.close()
                }
            }
        }
    }
}
