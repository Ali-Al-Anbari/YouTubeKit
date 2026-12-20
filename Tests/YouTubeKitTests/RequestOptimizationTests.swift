import Foundation
import XCTest
@testable import YouTubeKit

@available(iOS 15.0, watchOS 8.0, tvOS 15.0, macOS 12.0, *)
private final class MockURLProtocol: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    nonisolated(unsafe) static var recordedRequests: [URLRequest] = []

    static func reset(handler: @escaping (URLRequest) throws -> (HTTPURLResponse, Data)) {
        lock.lock()
        recordedRequests = []
        self.handler = handler
        lock.unlock()
    }

    static func snapshotRequests() -> [URLRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recordedRequests
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        Self.lock.lock()
        Self.recordedRequests.append(request)
        let currentHandler = Self.handler
        Self.lock.unlock()

        guard let currentHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data) = try currentHandler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@available(iOS 15.0, watchOS 8.0, tvOS 15.0, macOS 12.0, *)
final class RequestOptimizationTests: XCTestCase {
    private var tempCacheDir: URL!
    private var mockSession: URLSession!

    override func setUp() async throws {
        try await super.setUp()
        tempCacheDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("YouTubeKitRequestOptTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempCacheDir, withIntermediateDirectories: true)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockURLProtocol.self]
        mockSession = URLSession(configuration: config)
        await PlayerResourceCache.shared.configureForTesting(cacheDirectory: tempCacheDir)
    }

    override func tearDown() async throws {
        await PlayerResourceCache.shared.resetForTesting()
        try? FileManager.default.removeItem(at: tempCacheDir)
        try await super.tearDown()
    }

    private func jsonResponse(url: URL, status: Int = 200, json: [String: Any]) -> (HTTPURLResponse, Data) {
        let data = try! JSONSerialization.data(withJSONObject: json)
        let resp = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/2", headerFields: ["Content-Type": "application/json"])!
        return (resp, data)
    }

    static func bodyData(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        let bufferSize = 4096
        let buffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { buffer.deallocate() }
        while stream.hasBytesAvailable {
            let read = stream.read(buffer, maxLength: bufferSize)
            if read > 0 { data.append(buffer, count: read) } else { break }
        }
        return data
    }

    private func visionOSPlayerPayload(videoID: String, includeAudio: Bool = true, visitorData: String = "CgtWSVNJVE9SXzE=") -> [String: Any] {
        var adaptive: [[String: Any]] = []
        if includeAudio {
            adaptive.append([
                "itag": 140,
                "url": "https://rr1---sn.googlevideo.com/videoplayback?expire=1999999999&itag=140&sig=abc123",
                "mimeType": "audio/mp4; codecs=\"mp4a.40.2\"",
                "bitrate": 129000,
                "averageBitrate": 128000,
                "audioQuality": "AUDIO_QUALITY_MEDIUM",
                "audioSampleRate": "44100",
                "audioChannels": 2
            ])
        }
        return [
            "responseContext": ["visitorData": visitorData],
            "playabilityStatus": ["status": "OK"],
            "videoDetails": [
                "videoId": videoID,
                "title": "Test Song \(videoID)",
                "thumbnail": ["thumbnails": []]
            ],
            "streamingData": [
                "expiresInSeconds": "21540",
                "hlsManifestUrl": "https://manifest.googlevideo.com/api/manifest/hls_variant/expire/1999999999/file/index.m3u8",
                "adaptiveFormats": adaptive
            ]
        ]
    }

    func testCanonicalWWWURLsAvoidRedirects() throws {
        let yt = YouTube(videoID: "fJ9rUzIMcZQ")
        XCTAssertEqual(yt.watchURL.host, "www.youtube.com")
        XCTAssertEqual(yt.extendedWatchURL.host, "www.youtube.com")

        let html = #"{"assets":{"js":"/s/player/abc12345/player_ias.vflset/en_US/base.js"}}"#
        let jsURLString = try Extraction.jsURL(html: #"ytplayer.config = "# + html)
        XCTAssertTrue(jsURLString.hasPrefix("https://www.youtube.com/s/player/"), "Expected www.youtube.com, got \(jsURLString)")
    }

    func testAudioOnlyFastPathUsesZeroWatchHTMLAndOnePlayerRequestWhenWarm() async throws {
        MockURLProtocol.reset { request in
            let url = request.url!
            if url.path.contains("/youtubei/v1/visitor_id") {
                return self.jsonResponse(url: url, json: ["responseContext": ["visitorData": "CgtWSVNJVE9SXzE="]])
            }
            if url.path.contains("/youtubei/v1/player") {
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Youtube-Client-Name"), "101", "Fast path must call .visionOS only")
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Goog-Visitor-Id"), "CgtWSVNJVE9SXzE=")
                let body = Self.bodyData(of: request)
                let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                let vid = obj["videoId"] as? String ?? "unknown"
                return self.jsonResponse(url: url, json: self.visionOSPlayerPayload(videoID: vid))
            }
            XCTFail("Unexpected HTTP request on fast path: \(url.absoluteString)")
            throw URLError(.unsupportedURL)
        }

        // Cold first track: 1 visitor_id + 1 .visionOS player = 2 HTTP requests (0 /watch, 0 base.js, 0 .web)
        let first = YouTube(videoID: "fJ9rUzIMcZQ", methods: [.local], audioOnlyM4AIsSufficient: true, session: mockSession)
        let firstStreams = try await first.streams
        let firstHLS = try await first.livestreams
        XCTAssertEqual(firstStreams.count, 1)
        XCTAssertEqual(firstHLS.count, 1)

        let afterFirst = MockURLProtocol.snapshotRequests()
        XCTAssertEqual(afterFirst.count, 2)
        XCTAssertTrue(afterFirst[0].url!.path.contains("/visitor_id"))
        XCTAssertTrue(afterFirst[1].url!.path.contains("/player"))

        // Warm second track: ONLY 1 .visionOS player request (reuses cached visitorData)
        let second = YouTube(videoID: "XFkzRNyygfk", methods: [.local], audioOnlyM4AIsSufficient: true, session: mockSession)
        let secondStreams = try await second.streams
        XCTAssertEqual(secondStreams.count, 1)

        let afterSecond = MockURLProtocol.snapshotRequests()
        XCTAssertEqual(afterSecond.count, 3, "Second warm track must add exactly 1 HTTP request")
        XCTAssertTrue(afterSecond[2].url!.path.contains("/player"))
        XCTAssertFalse(afterSecond.contains { $0.url!.path.contains("/watch") })
        XCTAssertFalse(afterSecond.contains { $0.url!.path.contains("base.js") })
    }

    func testPersistedVisitorDataSurvivesRelaunch() async throws {
        MockURLProtocol.reset { request in
            let url = request.url!
            if url.path.contains("/youtubei/v1/visitor_id") {
                return self.jsonResponse(url: url, json: ["responseContext": ["visitorData": "CgtQRVJTSVNURUQ="]])
            }
            if url.path.contains("/youtubei/v1/player") {
                XCTAssertEqual(request.value(forHTTPHeaderField: "X-Goog-Visitor-Id"), "CgtQRVJTSVNURUQ=")
                return self.jsonResponse(url: url, json: self.visionOSPlayerPayload(videoID: "T6eK-2OQtew", visitorData: "CgtQRVJTSVNURUQ="))
            }
            throw URLError(.unsupportedURL)
        }

        let cold = YouTube(videoID: "T6eK-2OQtew", methods: [.local], audioOnlyM4AIsSufficient: true, session: mockSession)
        _ = try await cold.streams
        XCTAssertEqual(MockURLProtocol.snapshotRequests().count, 2)

        // Simulate app relaunch: clear in-memory cache while preserving disk directory
        await PlayerResourceCache.shared.clearMemoryOnlyForTesting()

        let relaunched = YouTube(videoID: "T6eK-2OQtew", methods: [.local], audioOnlyM4AIsSufficient: true, session: mockSession)
        _ = try await relaunched.streams
        let requests = MockURLProtocol.snapshotRequests()
        XCTAssertEqual(requests.count, 3, "Relaunch must reuse disk-persisted visitorData with 0 visitor_id fetch")
        XCTAssertEqual(requests.filter { $0.url!.path.contains("/visitor_id") }.count, 1)
    }

    func testConcurrentColdRequestsDeduplicateVisitorID() async throws {
        MockURLProtocol.reset { request in
            let url = request.url!
            if url.path.contains("/youtubei/v1/visitor_id") {
                Thread.sleep(forTimeInterval: 0.05)
                return self.jsonResponse(url: url, json: ["responseContext": ["visitorData": "CgtERURVUExJQ0FURUQ="]])
            }
            if url.path.contains("/youtubei/v1/player") {
                let body = Self.bodyData(of: request)
                let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                let vid = obj["videoId"] as? String ?? "unknown"
                return self.jsonResponse(url: url, json: self.visionOSPlayerPayload(videoID: vid, visitorData: "CgtERURVUExJQ0FURUQ="))
            }
            throw URLError(.unsupportedURL)
        }

        async let s1 = YouTube(videoID: "vid00000001", methods: [.local], audioOnlyM4AIsSufficient: true, session: mockSession).streams
        async let s2 = YouTube(videoID: "vid00000002", methods: [.local], audioOnlyM4AIsSufficient: true, session: mockSession).streams
        let (r1, r2) = try await (s1, s2)
        XCTAssertEqual(r1.count, 1)
        XCTAssertEqual(r2.count, 1)

        let requests = MockURLProtocol.snapshotRequests()
        XCTAssertEqual(requests.filter { $0.url!.path.contains("/visitor_id") }.count, 1, "Concurrent cold calls must share 1 visitor_id request")
        XCTAssertEqual(requests.filter { $0.url!.path.contains("/player") }.count, 2)
    }

    func testRateLimit429AndBotCheckFailFastWithoutFallbackAmplification() async throws {
        MockURLProtocol.reset { request in
            let url = request.url!
            if url.path.contains("/youtubei/v1/visitor_id") {
                return self.jsonResponse(url: url, json: ["responseContext": ["visitorData": "CgtGUkVTSA=="]])
            }
            if url.path.contains("/youtubei/v1/player") {
                return self.jsonResponse(url: url, status: 429, json: ["error": ["code": 429, "message": "Too Many Requests"]])
            }
            XCTFail("Must not issue fallback requests on HTTP 429: \(url.absoluteString)")
            throw URLError(.badServerResponse)
        }

        let yt = YouTube(videoID: "fJ9rUzIMcZQ", methods: [.local], audioOnlyM4AIsSufficient: true, session: mockSession)
        do {
            _ = try await yt.streams
            XCTFail("Expected rateLimited error")
        } catch let error as YouTubeKitError {
            XCTAssertEqual(error, .rateLimited)
        }
        XCTAssertEqual(MockURLProtocol.snapshotRequests().count, 2, "Must fail immediately after 429 with zero /watch or .web fallback")

        // Also verify LOGIN_REQUIRED bot check on a fresh visitorData fails fast without fallback
        MockURLProtocol.reset { request in
            let url = request.url!
            if url.path.contains("/youtubei/v1/player") {
                return self.jsonResponse(url: url, json: [
                    "playabilityStatus": [
                        "status": "LOGIN_REQUIRED",
                        "reason": "Sign in to confirm you’re not a bot"
                    ]
                ])
            }
            XCTFail("Must not retry or fall back on fresh-token bot check: \(url.absoluteString)")
            throw URLError(.badServerResponse)
        }

        let yt2 = YouTube(videoID: "XFkzRNyygfk", methods: [.local], audioOnlyM4AIsSufficient: true, session: mockSession)
        do {
            _ = try await yt2.streams
            XCTFail("Expected rateLimited error")
        } catch let error as YouTubeKitError {
            XCTAssertEqual(error, .rateLimited)
        }
        XCTAssertEqual(MockURLProtocol.snapshotRequests().count, 1)
    }

    func testPlayabilityErrorsAvoidExtraWatchRequests() async throws {
        MockURLProtocol.reset { request in
            let url = request.url!
            if url.path.contains("/youtubei/v1/visitor_id") {
                return self.jsonResponse(url: url, json: ["responseContext": ["visitorData": "CgtWSVNJVE9S"]])
            }
            if url.path.contains("/youtubei/v1/player") {
                let body = Self.bodyData(of: request)
                let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                let vid = obj["videoId"] as? String ?? ""
                if vid == "unavail0001" {
                    return self.jsonResponse(url: url, json: ["playabilityStatus": ["status": "ERROR", "reason": "This video is unavailable"]])
                }
                if vid == "private0001" {
                    return self.jsonResponse(url: url, json: ["playabilityStatus": ["status": "LOGIN_REQUIRED", "reason": "This is a private video"]])
                }
                if vid == "agerest0001" {
                    return self.jsonResponse(url: url, json: ["playabilityStatus": ["status": "LOGIN_REQUIRED", "reason": "Sign in to confirm your age"]])
                }
            }
            XCTFail("Unexpected request: \(url.absoluteString)")
            throw URLError(.unsupportedURL)
        }

        do {
            _ = try await YouTube(videoID: "unavail0001", methods: [.local], audioOnlyM4AIsSufficient: true, session: mockSession).streams
            XCTFail("Expected videoUnavailable")
        } catch let error as YouTubeKitError {
            XCTAssertEqual(error, .videoUnavailable)
        }

        do {
            _ = try await YouTube(videoID: "private0001", methods: [.local], audioOnlyM4AIsSufficient: true, session: mockSession).streams
            XCTFail("Expected videoPrivate")
        } catch let error as YouTubeKitError {
            XCTAssertEqual(error, .videoPrivate)
        }

        let ageYT = YouTube(videoID: "agerest0001", methods: [.local], audioOnlyM4AIsSufficient: true, session: mockSession)
        do {
            _ = try await ageYT.streams
            XCTFail("Expected videoAgeRestricted")
        } catch let error as YouTubeKitError {
            XCTAssertEqual(error, .videoAgeRestricted)
            let isAge = try await ageYT.ageRestricted
            XCTAssertTrue(isAge, "ageRestricted must use cached playability result without fetching /watch HTML")
        }
        XCTAssertFalse(MockURLProtocol.snapshotRequests().contains { $0.url!.path.contains("/watch") })
    }

    func testBaseJSIsDeduplicatedAndPersistedAcrossRelaunches() async throws {
        MockURLProtocol.reset { request in
            let url = request.url!
            if url.path.contains("base.js") {
                Thread.sleep(forTimeInterval: 0.05)
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/2", headerFields: nil)!
                return (resp, Data("var signatureTimestamp=20123;".utf8))
            }
            throw URLError(.unsupportedURL)
        }

        let jsURL = URL(string: "https://www.youtube.com/s/player/abcd1234/player_ias.vflset/en_US/base.js")!
        async let j1 = PlayerResourceCache.shared.playerJS(from: jsURL, session: mockSession)
        async let j2 = PlayerResourceCache.shared.playerJS(from: jsURL, session: mockSession)
        let (s1, s2) = try await (j1, j2)
        XCTAssertEqual(s1, "var signatureTimestamp=20123;")
        XCTAssertEqual(s2, s1)
        XCTAssertEqual(MockURLProtocol.snapshotRequests().count, 1, "Concurrent base.js fetches must share 1 HTTP request")

        // Simulate relaunch: memory cleared, disk persists
        await PlayerResourceCache.shared.clearMemoryOnlyForTesting()
        let s3 = try await PlayerResourceCache.shared.playerJS(from: jsURL, session: mockSession)
        XCTAssertEqual(s3, s1)
        XCTAssertEqual(MockURLProtocol.snapshotRequests().count, 1, "Relaunch must read persisted base.js with 0 network requests")
    }

    func testStalePersistedVisitorTokenRefreshesAtMostOnceOnBotCheck() async throws {
        var visitorFetchCount = 0
        MockURLProtocol.reset { request in
            let url = request.url!
            if url.path.contains("/youtubei/v1/visitor_id") {
                visitorFetchCount += 1
                return self.jsonResponse(url: url, json: ["responseContext": ["visitorData": "TOKEN_\(visitorFetchCount)"]])
            }
            if url.path.contains("/youtubei/v1/player") {
                let token = request.value(forHTTPHeaderField: "X-Goog-Visitor-Id") ?? ""
                if token == "TOKEN_1" {
                    return self.jsonResponse(url: url, json: [
                        "playabilityStatus": ["status": "LOGIN_REQUIRED", "reason": "Sign in to confirm you're not a bot"]
                    ])
                }
                // Even TOKEN_2 fails -> must stop immediately without looping!
                return self.jsonResponse(url: url, json: [
                    "playabilityStatus": ["status": "LOGIN_REQUIRED", "reason": "Sign in to confirm you're not a bot"]
                ])
            }
            XCTFail("Unexpected fallback request: \(url.absoluteString)")
            throw URLError(.unsupportedURL)
        }

        // Seed disk cache with TOKEN_1 and simulate relaunch so TOKEN_1 is marked fromPersistedDisk
        await PlayerResourceCache.shared.recordVisitorData("TOKEN_1")
        await PlayerResourceCache.shared.clearMemoryOnlyForTesting()
        visitorFetchCount = 1

        let yt = YouTube(videoID: "fJ9rUzIMcZQ", methods: [.local], audioOnlyM4AIsSufficient: true, session: mockSession)
        do {
            _ = try await yt.streams
            XCTFail("Expected rateLimited after single stale-token refresh failed")
        } catch let error as YouTubeKitError {
            XCTAssertEqual(error, .rateLimited)
        }

        let requests = MockURLProtocol.snapshotRequests()
        XCTAssertEqual(requests.filter { $0.url!.path.contains("/visitor_id") }.count, 1, "Must refresh stale disk token at most once")
        XCTAssertEqual(requests.filter { $0.url!.path.contains("/player") }.count, 2, "Initial attempt + single retry after refresh only")
    }

    func testFallbackToWebOnlyTriggersOnFormatGapAndUsesCanonicalWWW() async throws {
        MockURLProtocol.reset { request in
            let url = request.url!
            XCTAssertEqual(url.host, "www.youtube.com", "No bare youtube.com redirects allowed on fallback")
            if url.path.contains("/youtubei/v1/visitor_id") {
                return self.jsonResponse(url: url, json: ["responseContext": ["visitorData": "CgtGQUxMQkFDSw=="]])
            }
            if url.path.contains("/youtubei/v1/player") {
                let clientName = request.value(forHTTPHeaderField: "X-Youtube-Client-Name")
                if clientName == "101" {
                    // Format gap: playability OK, but no audio formats returned
                    return self.jsonResponse(url: url, json: self.visionOSPlayerPayload(videoID: "fallback001", includeAudio: false, visitorData: "CgtGQUxMQkFDSw=="))
                }
                // .web fallback succeeds with native M4A
                return self.jsonResponse(url: url, json: self.visionOSPlayerPayload(videoID: "fallback001", includeAudio: true, visitorData: "CgtGQUxMQkFDSw=="))
            }
            if url.path.contains("/watch") {
                let html = """
                <html><script>
                var ytInitialPlayerResponse = {"playabilityStatus":{"status":"OK"}};
                ytcfg.set({"VISITOR_DATA":"CgtGQUxMQkFDSw=="});
                ytplayer.config = {"assets":{"js":"/s/player/abcd1234/player_ias.vflset/en_US/base.js"}};
                </script></html>
                """
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/2", headerFields: nil)!
                return (resp, Data(html.utf8))
            }
            if url.path.contains("base.js") {
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/2", headerFields: nil)!
                return (resp, Data("var signatureTimestamp:20515;".utf8))
            }
            XCTFail("Unexpected URL: \(url.absoluteString)")
            throw URLError(.unsupportedURL)
        }

        let yt = YouTube(videoID: "fallback001", methods: [.local], audioOnlyM4AIsSufficient: true, session: mockSession)
        let streams = try await yt.streams
        XCTAssertEqual(streams.count, 1)
        let requests = MockURLProtocol.snapshotRequests()
        XCTAssertTrue(requests.contains { $0.url!.path.contains("/watch") })
        XCTAssertTrue(requests.contains { $0.url!.path.contains("base.js") })
        XCTAssertEqual(requests.filter { $0.url!.path.contains("/youtubei/v1/player") }.count, 2, "1 .visionOS + 1 .web fallback only")
    }
}
