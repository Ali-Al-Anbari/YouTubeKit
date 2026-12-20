//
//  PlayerResourceCache.swift
//  YouTubeKit
//

import CryptoKit
import Foundation

@available(iOS 13.0, watchOS 6.0, tvOS 13.0, macOS 10.15, *)
actor PlayerResourceCache {
    static let shared = PlayerResourceCache()

    struct VisitorSession: Codable, Equatable, Sendable {
        let visitorData: String
        let fetchedAt: Date
        var fromPersistedDisk: Bool = false

        enum CodingKeys: String, CodingKey {
            case visitorData
            case fetchedAt
        }
    }

    private static let visitorTTL: TimeInterval = 12 * 60 * 60
    private static let staleRefreshAge: TimeInterval = 60 * 60
    private static let playerJSTTL: TimeInterval = 7 * 24 * 60 * 60
    private static let maxCachedPlayerJS = 2

    private var cacheDirectory: URL
    private var cachedVisitor: VisitorSession?
    private var refreshedPersistedVisitorData: String?
    private var inFlightVisitorTask: Task<VisitorSession, Error>?

    private var playerJSOrder: [URL] = []
    private var playerJSMemory: [URL: String] = [:]
    private var inFlightPlayerJS: [URL: Task<String, Error>] = [:]

    init(cacheDirectory: URL? = nil) {
        self.cacheDirectory = cacheDirectory ?? Self.defaultCacheDirectory()
    }

    private static func defaultCacheDirectory() -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("YouTubeKit", isDirectory: true)
    }

    // MARK: HTTP status / redirect validation

    static func validateHTTPResponse(_ response: URLResponse) throws {
        if let url = response.url {
            let host = url.host?.lowercased() ?? ""
            let path = url.path.lowercased()
            if host.contains("google.com") && path.contains("/sorry") {
                throw YouTubeKitError.rateLimited
            }
        }
        if let http = response as? HTTPURLResponse, http.statusCode == 429 {
            throw YouTubeKitError.rateLimited
        }
    }

    // MARK: Session visitorData

    func visitorSession(
        session: URLSession = .shared,
        now: Date = Date()
    ) async throws -> VisitorSession {
        if let cached = cachedVisitor, now.timeIntervalSince(cached.fetchedAt) < Self.visitorTTL {
            return cached
        }

        if let persisted = loadVisitorFromDisk(now: now) {
            cachedVisitor = persisted
            return persisted
        }

        if let existing = inFlightVisitorTask {
            return try await existing.value
        }

        let task = Task<VisitorSession, Error> {
            let token = try await InnerTube.fetchVisitorData(session: session)
            return VisitorSession(visitorData: token, fetchedAt: Date(), fromPersistedDisk: false)
        }
        inFlightVisitorTask = task
        do {
            let fresh = try await task.value
            inFlightVisitorTask = nil
            cachedVisitor = fresh
            saveVisitorToDisk(fresh)
            return fresh
        } catch {
            inFlightVisitorTask = nil
            throw error
        }
    }

    /// Refreshes a persisted or aged (>1h) visitor token at most once to distinguish
    /// stale session tokens from an active IP rate limit without ever looping.
    func refreshStaleVisitorSessionIfEligible(
        previous: VisitorSession,
        session: URLSession = .shared,
        now: Date = Date()
    ) async throws -> VisitorSession? {
        let isEligible = previous.fromPersistedDisk || now.timeIntervalSince(previous.fetchedAt) >= Self.staleRefreshAge
        guard isEligible, refreshedPersistedVisitorData != previous.visitorData else {
            return nil
        }
        refreshedPersistedVisitorData = previous.visitorData
        if cachedVisitor?.visitorData == previous.visitorData {
            cachedVisitor = nil
        }
        removeVisitorFromDisk()
        return try await visitorSession(session: session, now: now)
    }

    func recordVisitorData(_ visitorData: String, now: Date = Date()) {
        let trimmed = visitorData.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if cachedVisitor?.visitorData == trimmed { return }
        let updated = VisitorSession(visitorData: trimmed, fetchedAt: now, fromPersistedDisk: false)
        cachedVisitor = updated
        saveVisitorToDisk(updated)
    }

    // MARK: Player base.js cache + in-flight deduplication

    func playerJS(from url: URL, session: URLSession = .shared) async throws -> String {
        let normalized = Self.canonicalYouTubeURL(url)
        if let cached = playerJSMemory[normalized] {
            promotePlayerJSKey(normalized)
            return cached
        }
        if let diskJS = loadPlayerJSFromDisk(for: normalized) {
            storePlayerJSInMemory(diskJS, for: normalized)
            return diskJS
        }
        if let existing = inFlightPlayerJS[normalized] {
            return try await existing.value
        }

        let task = Task<String, Error> {
            let (data, response) = try await session.data(from: normalized)
            try Self.validateHTTPResponse(response)
            guard let text = String(data: data, encoding: .utf8), !text.isEmpty else {
                throw YouTubeKitError.extractError
            }
            return text
        }
        inFlightPlayerJS[normalized] = task
        do {
            let js = try await task.value
            inFlightPlayerJS[normalized] = nil
            storePlayerJSInMemory(js, for: normalized)
            savePlayerJSToDisk(js, for: normalized)
            return js
        } catch {
            inFlightPlayerJS[normalized] = nil
            throw error
        }
    }

    func invalidatePlayerJS(for url: URL) {
        let normalized = Self.canonicalYouTubeURL(url)
        playerJSMemory.removeValue(forKey: normalized)
        playerJSOrder.removeAll { $0 == normalized }
        inFlightPlayerJS.removeValue(forKey: normalized)?.cancel()
        try? FileManager.default.removeItem(at: playerJSFileURL(for: normalized))
    }

    // MARK: Testing helpers

    func configureForTesting(cacheDirectory: URL) {
        self.cacheDirectory = cacheDirectory
        clearMemoryOnlyForTesting()
    }

    func clearMemoryOnlyForTesting() {
        cachedVisitor = nil
        refreshedPersistedVisitorData = nil
        inFlightVisitorTask?.cancel()
        inFlightVisitorTask = nil
        playerJSMemory.removeAll()
        playerJSOrder.removeAll()
        for task in inFlightPlayerJS.values { task.cancel() }
        inFlightPlayerJS.removeAll()
    }

    func clearAllCaches() {
        clearMemoryOnlyForTesting()
        try? FileManager.default.removeItem(at: visitorFileURL)
        try? FileManager.default.removeItem(at: playerJSDirectory)
    }

    func resetForTesting() {
        clearMemoryOnlyForTesting()
        cacheDirectory = Self.defaultCacheDirectory()
    }

    // MARK: Private helpers

    private static func canonicalYouTubeURL(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.host?.lowercased() == "youtube.com" else {
            return url
        }
        components.host = "www.youtube.com"
        return components.url ?? url
    }

    private var visitorFileURL: URL {
        cacheDirectory.appendingPathComponent("visitor-session.json", isDirectory: false)
    }

    private var playerJSDirectory: URL {
        cacheDirectory.appendingPathComponent("player-js", isDirectory: true)
    }

    private func playerJSFileURL(for url: URL) -> URL {
        let digest = SHA256.hash(data: Data(url.absoluteString.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return playerJSDirectory.appendingPathComponent("\(hex).js", isDirectory: false)
    }

    private func loadVisitorFromDisk(now: Date) -> VisitorSession? {
        guard let data = try? Data(contentsOf: visitorFileURL),
              var decoded = try? JSONDecoder().decode(VisitorSession.self, from: data),
              !decoded.visitorData.isEmpty,
              now.timeIntervalSince(decoded.fetchedAt) < Self.visitorTTL else {
            return nil
        }
        decoded.fromPersistedDisk = true
        return decoded
    }

    private func saveVisitorToDisk(_ session: VisitorSession) {
        do {
            try FileManager.default.createDirectory(at: cacheDirectory, withIntermediateDirectories: true)
            let data = try JSONEncoder().encode(session)
            try data.write(to: visitorFileURL, options: .atomic)
        } catch {
            // Disk persistence is best-effort.
        }
    }

    private func removeVisitorFromDisk() {
        try? FileManager.default.removeItem(at: visitorFileURL)
    }

    private func promotePlayerJSKey(_ url: URL) {
        playerJSOrder.removeAll { $0 == url }
        playerJSOrder.insert(url, at: 0)
    }

    private func storePlayerJSInMemory(_ js: String, for url: URL) {
        playerJSMemory[url] = js
        promotePlayerJSKey(url)
        while playerJSOrder.count > Self.maxCachedPlayerJS {
            let evicted = playerJSOrder.removeLast()
            playerJSMemory.removeValue(forKey: evicted)
        }
    }

    private func loadPlayerJSFromDisk(for url: URL) -> String? {
        let file = playerJSFileURL(for: url)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let modified = attrs[.modificationDate] as? Date,
              Date().timeIntervalSince(modified) < Self.playerJSTTL,
              let data = try? Data(contentsOf: file),
              let js = String(data: data, encoding: .utf8),
              !js.isEmpty else {
            return nil
        }
        return js
    }

    private func savePlayerJSToDisk(_ js: String, for url: URL) {
        do {
            try FileManager.default.createDirectory(at: playerJSDirectory, withIntermediateDirectories: true)
            let file = playerJSFileURL(for: url)
            try Data(js.utf8).write(to: file, options: .atomic)
            prunePlayerJSDiskCache()
        } catch {
            // Disk persistence is best-effort.
        }
    }

    private func prunePlayerJSDiskCache() {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: playerJSDirectory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles
        ), files.count > Self.maxCachedPlayerJS else {
            return
        }
        let sorted = files.sorted { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da > db
        }
        for stale in sorted.dropFirst(Self.maxCachedPlayerJS) {
            try? FileManager.default.removeItem(at: stale)
        }
    }
}
