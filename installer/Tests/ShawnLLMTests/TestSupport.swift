import Foundation
import ShawnCore
import ShawnSync
import XCTest
@testable import ShawnLLM

/// A throwaway directory, removed when the test ends.
final class TempDirectory {
    let url: URL

    init() {
        url = URL(fileURLWithPath: "/tmp").appendingPathComponent("shawn-llm-tests-\(UUID().uuidString.prefix(8))").resolvingSymlinksInPath()
        try! FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    }

    deinit { try? FileManager.default.removeItem(at: url) }

    @discardableResult
    func write(_ path: String, _ contents: String, permissions: Int? = nil) -> URL {
        let file = url.appendingPathComponent(path)
        try! FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data(contents.utf8).write(to: file)
        if let permissions { try! FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: file.path) }
        return file
    }

    func read(_ path: String) -> String? { try? String(contentsOf: url.appendingPathComponent(path), encoding: .utf8) }

    /// A sandbox machine rooted here.
    var environment: SystemEnvironment {
        let environment = SystemEnvironment.sandbox(root: url, baseEnvironment: ["PATH": "/usr/bin:/bin"])
        for folder in [environment.home, environment.temporaryDirectory] {
            try! FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        return environment
    }
}

/// Answers GET requests from a table of URL fragments.
final class FakeTransport: HTTPTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [(fragment: String, status: Int, body: String)] = []
    private var seen: [URL] = []

    func answer(_ fragment: String, status: Int = 200, _ body: String = "") {
        lock.withLock { answers.append((fragment, status, body)) }
    }

    var urls: [URL] { lock.withLock { seen } }

    func get(_ url: URL, headers: [String: String], timeout: TimeInterval) async throws -> (Data, HTTPURLResponse) {
        let answer = lock.withLock {
            seen.append(url)
            return answers.last { url.absoluteString.contains($0.fragment) }
        }
        guard let answer else { throw URLError(.notConnectedToInternet) }
        return (Data(answer.body.utf8), HTTPURLResponse(url: url, statusCode: answer.status, httpVersion: nil, headerFields: nil)!)
    }
}
