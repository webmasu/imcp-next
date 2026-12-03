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

    /// A helper from another build must not run, so a missing or edited file counts as changed.
    func testChangedFilesListsMissingAndEditedFiles() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data("helper".utf8).write(to: directory.appendingPathComponent("same"))
        try Data("edited".utf8).write(to: directory.appendingPathComponent("edited"))
        let digest = "e81d3b0e9d82feaaf5f6e55bdff24731d7eee08632ffa63801e6397290c5d20a"  // SHA-256 of "helper"
        let expected = ["same": digest, "edited": digest, "missing": digest]
        XCTAssertEqual(LocalScript.changedFiles(expected, in: directory), ["edited", "missing"])
        XCTAssertEqual(LocalScript.changedFiles(["same": digest], in: directory), [])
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
