import Foundation
import XCTest
@testable import YouTubeKit

private final class CancellationProbeURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    static var startedPaths: [String] = []
    static var stoppedPaths: [String] = []
    static var onStart: ((String, CancellationProbeURLProtocol) -> Void)?

    static func reset() {
        lock.lock()
        startedPaths = []
        stoppedPaths = []
        onStart = nil
        lock.unlock()
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let path = request.url?.path ?? ""
        Self.lock.lock()
        Self.startedPaths.append(path)
        let handler = Self.onStart
        Self.lock.unlock()
        handler?(path, self)
    }

    override func stopLoading() {
        let path = request.url?.path ?? ""
        Self.lock.lock()
        Self.stoppedPaths.append(path)
        Self.lock.unlock()
    }

    func finishJSON(_ json: String, statusCode: Int = 200) {
        let url = request.url ?? URL(string: "https://www.youtube.com")!
        let response = HTTPURLResponse(url: url, statusCode: statusCode, httpVersion: "HTTP/1.1", headerFields: [
            "Content-Type": "application/json"
        ])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(json.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

final class NetworkCancellationTests: XCTestCase {
    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [CancellationProbeURLProtocol.self]
        return URLSession(configuration: config)
    }

    override func tearDown() {
        CancellationProbeURLProtocol.reset()
        super.tearDown()
    }

    func testCancellingYouTubeStreamsImmediatelyAbortsUnderlyingURLSessionTaskWithoutFallback() async {
        CancellationProbeURLProtocol.reset()
        let session = makeSession()

        // Seed visitor token so YouTube.streams goes straight to `/youtubei/v1/player`.
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ytk-cancel-\(UUID().uuidString)")
        let cache = PlayerResourceCache(cacheDirectory: tempDir)
        await cache.recordVisitorData("CgtTESTVISITOR")
        await PlayerResourceCache.shared.recordVisitorData("CgtTESTVISITOR")

        let playerStarted = expectation(description: "/player started")
        CancellationProbeURLProtocol.onStart = { path, _ in
            if path.contains("/player") {
                playerStarted.fulfill()
                // Hold the request open to simulate slow cellular network until cancelled.
            }
        }

        let youtube = YouTube(videoID: "cancelTest11", methods: [.local], audioOnlyM4AIsSufficient: true, session: session)
        let task = Task {
            try await youtube.streams
        }

        await fulfillment(of: [playerStarted], timeout: 2.0)
        task.cancel()

        do {
            _ = try await task.value
            XCTFail("Expected CancellationError")
        } catch is CancellationError {
            // Expected
        } catch {
            XCTFail("Expected CancellationError, got \(error)")
        }

        // Allow URLProtocol stopLoading callback to settle.
        try? await Task.sleep(nanoseconds: 100_000_000)

        XCTAssertTrue(
            CancellationProbeURLProtocol.stoppedPaths.contains { $0.contains("/player") },
            "Underlying URLSessionDataTask for /player must be aborted immediately on Task cancellation"
        )
        XCTAssertEqual(
            CancellationProbeURLProtocol.startedPaths.count,
            1,
            "Cancelled request must not trigger fallback /watch or .web requests"
        )
        try? FileManager.default.removeItem(at: tempDir)
    }

    func testCancellingSpeculativeCallerDoesNotAbortSharedVisitorSessionNeededByActivePlayback() async throws {
        CancellationProbeURLProtocol.reset()
        let session = makeSession()
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("ytk-shared-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let cache = PlayerResourceCache(cacheDirectory: tempDir)

        let visitorStarted = expectation(description: "/visitor_id started")
        let lock = NSLock()
        var pendingProtocol: CancellationProbeURLProtocol?

        CancellationProbeURLProtocol.onStart = { path, proto in
            if path.contains("/visitor_id") {
                lock.lock()
                pendingProtocol = proto
                lock.unlock()
                visitorStarted.fulfill()
            }
        }

        // Speculative caller initiates the shared visitorSession fetch.
        let speculativeTask = Task {
            try await cache.visitorSession(session: session)
        }
        await fulfillment(of: [visitorStarted], timeout: 2.0)

        // Active playback caller joins the exact same in-flight visitorSession fetch.
        let activePlaybackTask = Task {
            try await cache.visitorSession(session: session)
        }
        try? await Task.sleep(nanoseconds: 50_000_000)

        // Speculative caller is cancelled while active playback still needs visitorData.
        speculativeTask.cancel()
        try? await Task.sleep(nanoseconds: 50_000_000)

        XCTAssertTrue(
            CancellationProbeURLProtocol.stoppedPaths.isEmpty,
            "Cancelling a speculative caller must NOT abort the shared /visitor_id request"
        )

        // Complete the shared /visitor_id network response.
        lock.lock()
        let proto = pendingProtocol
        lock.unlock()
        proto?.finishJSON(#"{"responseContext":{"visitorData":"CgtSHAREDOK"}}"#)

        let activeResult = try await activePlaybackTask.value
        XCTAssertEqual(activeResult.visitorData, "CgtSHAREDOK")
        XCTAssertEqual(CancellationProbeURLProtocol.startedPaths.count, 1)
    }
}
