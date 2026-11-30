import Foundation
import XCTest

final class LocalScriptTests: XCTestCase {
    /// Far more reads wait than Swift's cooperative pool has threads.
    /// If each waiting read held a thread, none would be left to write.
    func testManyWaitingReadsHoldNoThreads() async throws {
        let pipes = (0 ..< ProcessInfo.processInfo.activeProcessorCount * 8).map { _ in Pipe() }
        let readers = pipes.map { pipe in Task { try await LocalScript.readToEnd(pipe.fileHandleForReading) } }
        for (index, pipe) in pipes.enumerated() {
            try await LocalScript.write(Data("reply \(index)".utf8), to: pipe.fileHandleForWriting)
            try pipe.fileHandleForWriting.close()
        }
        for (index, reader) in readers.enumerated() {
            let reply = try await reader.value
            XCTAssertEqual(String(decoding: reply, as: UTF8.self), "reply \(index)")
        }
    }

    func testTransferLargerThanThePipeBuffer() async throws {
        let pipe = Pipe()
        let payload = Data((0 ..< 3_000_000).map { UInt8(truncatingIfNeeded: $0) })
        let reader = Task { try await LocalScript.readToEnd(pipe.fileHandleForReading) }
        try await LocalScript.write(payload, to: pipe.fileHandleForWriting)
        try pipe.fileHandleForWriting.close()
        let received = try await reader.value
        XCTAssertEqual(received, payload)
    }

    func testWriteFailsWhenNothingReads() async throws {
        let pipe = Pipe()
        _ = fcntl(pipe.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try pipe.fileHandleForReading.close()
        do {
            try await LocalScript.write(Data("request".utf8), to: pipe.fileHandleForWriting)
            XCTFail("A write without a reader succeeded.")
        } catch let error as POSIXError {
            XCTAssertEqual(error.code, .EPIPE)
        }
    }
}
