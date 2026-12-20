//
//  YouTube.swift
//  YouTubeKit
//
//  Created by Alexander Eichhorn on 04.09.21.
//

import Foundation
@preconcurrency import os.log

@available(iOS 13.0, watchOS 6.0, tvOS 13.0, macOS 10.15, *)
public class YouTube {
    
    private var _js: String?
    private var _jsURL: URL?
    
    private var _videoInfos: [InnerTube.VideoInfo]?
    
    private var _watchHTML: String?
    private var _embedHTML: String?
    private var playerConfigArgs: [String: Any]?
    private var _ageRestricted: Bool?
    private var _signatureTimestamp: Int?
    private var _ytcfg: Extraction.YtCfg?
    
    private var _fmtStreams: [Stream]?
    
    private var initialData: Data?

    /// Represents a property that provides metadata for a YouTube video.
    ///
    /// This property allows you to retrieve metadata for a YouTube video asynchronously.
    /// - Note: Currently doesn't respect `method` set. It always uses `.local`
    public var metadata: YouTubeMetadata? {
        get async throws {
            return .metadata(from: try await videoDetails)
        }
    }

    public static func clearSharedResourceCache() async {
        await PlayerResourceCache.shared.clearAllCaches()
    }

    public let videoID: String
    
    var watchURL: URL {
        URL(string: "https://www.youtube.com/watch?v=\(videoID)")!
    }
    
    var extendedWatchURL: URL {
        URL(string: "https://www.youtube.com/watch?v=\(videoID)&bpctr=9999999999&has_verified=1")!
    }
    
    var embedURL: URL {
        URL(string: "https://www.youtube.com/embed/\(videoID)")!
    }
    
    // stream monostate TODO
    
    private var author: String?
    private var title: String?
    private var publishDate: String?
    
    let useOAuth: Bool
    let allowOAuthCache: Bool
    private let audioOnlyM4AIsSufficient: Bool
    private let session: URLSession
    
    let methods: [ExtractionMethod]
    
    private let log = OSLog(YouTube.self)
    
    /// - parameter methods: Methods used to extract streams from the video - ordered by priority (Default: `local` on iOS, macOS, tvOS, visionOS; `remote` on watchOS)
    /// - parameter audioOnlyM4AIsSufficient: Skip the progressive-stream fallback when a native audio-only M4A stream is already available.
    public init(
        videoID: String,
        proxies: [String: URL] = [:],
        useOAuth: Bool = false,
        allowOAuthCache: Bool = false,
        methods: [ExtractionMethod] = .default,
        audioOnlyM4AIsSufficient: Bool = false,
        session: URLSession = .shared
    ) {
        self.videoID = videoID
        self.useOAuth = useOAuth
        self.allowOAuthCache = allowOAuthCache
        self.audioOnlyM4AIsSufficient = audioOnlyM4AIsSufficient
        self.session = session
        // TODO: install proxies if needed
        
        if methods.isEmpty {
#if canImport(JavaScriptCore)
            self.methods = [.local]
#else
            self.methods = [.remote]
#endif
        } else {
            self.methods = methods.removeDuplicates()
        }
    }
    
    /// - parameter methods: Methods used to extract streams from the video - ordered by priority (Default: `local` on iOS, macOS, tvOS, visionOS; `remote` on watchOS)
    /// - parameter audioOnlyM4AIsSufficient: Skip the progressive-stream fallback when a native audio-only M4A stream is already available.
    public convenience init(
        url: URL,
        proxies: [String: URL] = [:],
        useOAuth: Bool = false,
        allowOAuthCache: Bool = false,
        methods: [ExtractionMethod] = .default,
        audioOnlyM4AIsSufficient: Bool = false,
        session: URLSession = .shared
    ) {
        let videoID = Extraction.extractVideoID(from: url.absoluteString) ?? ""
        self.init(
            videoID: videoID,
            proxies: proxies,
            useOAuth: useOAuth,
            allowOAuthCache: allowOAuthCache,
            methods: methods,
            audioOnlyM4AIsSufficient: audioOnlyM4AIsSufficient,
            session: session
        )
    }
    
    
    private var watchHTML: String {
        get async throws {
            if let cached = _watchHTML {
                return cached
            }
            var request = URLRequest(url: extendedWatchURL)
            request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
            request.setValue("en-US,en", forHTTPHeaderField: "accept-language")
            request.httpShouldHandleCookies = false
            let (data, response) = try await session.data(for: request)
            try PlayerResourceCache.validateHTTPResponse(response)
            _watchHTML = String(data: data, encoding: .utf8) ?? ""
            return _watchHTML!
        }
    }
    
    private var embedHTML: String {
        get async throws {
            if let cached = _embedHTML {
                return cached
            }
            var request = URLRequest(url: embedURL)
            request.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
            request.setValue("en-US,en", forHTTPHeaderField: "accept-language")
            request.setValue("https://www.reddit.com/", forHTTPHeaderField: "Referer")
            request.httpShouldHandleCookies = false
            let (data, response) = try await session.data(for: request)
            try PlayerResourceCache.validateHTTPResponse(response)
            _embedHTML = String(data: data, encoding: .utf8) ?? ""
            return _embedHTML!
        }
    }
    
    
    /// check whether the video is available
    public func checkAvailability() async throws {
        let (status, messages) = try Extraction.playabilityStatus(watchHTML: await watchHTML)

        for reason in messages {
            switch status {
            case .unplayable:
                if reason?.starts(with: "Join this channel to get access to members-only content") ?? false { // TODO: original compared to tuple
                    throw YouTubeKitError.membersOnly
                }
            case .loginRequired:
                if reason.map({ $0.starts(with: "This is a private video") || $0.starts(with: "This video is private") }) ?? false { // TODO: original: reason == ["This is a private video. ", "Please sign in to verify that you may see it."] {
                    throw YouTubeKitError.videoPrivate
                }
            case .error:
                throw YouTubeKitError.videoUnavailable
            case .liveStream:
                let streamingData = try await videoInfos.map { $0.streamingData }
                if streamingData.allSatisfy({ $0?.hlsManifestUrl == nil }) {
                    throw YouTubeKitError.liveStreamError
                }
                continue
            case .ok, .none:
                continue
            }
        }
    }
    
    public var ageRestricted: Bool {
        get async throws {
            if let cached = _ageRestricted {
                return cached
            }
            
            _ageRestricted = try await Extraction.isAgeRestricted(watchHTML: watchHTML)
            return _ageRestricted!
        }
    }
    
    var jsURL: URL {
        get async throws {
            if let cached = _jsURL {
                return cached
            }
            
            if try await ageRestricted {
                _jsURL = try await URL(string: Extraction.jsURL(html: embedHTML))!
            } else {
                _jsURL = try await URL(string: Extraction.jsURL(html: watchHTML))!
            }
            return _jsURL!
        }
    }
    
    var js: String {
        get async throws {
            if let cached = _js {
                return cached
            }
            
            let jsURL = try await jsURL
            let fetched = try await PlayerResourceCache.shared.playerJS(from: jsURL, session: session)
            _js = fetched
            return fetched
        }
    }

    var signatureTimestamp: Int? {
        get async throws {
            if let cached = _signatureTimestamp {
                return cached
            }
            
            _signatureTimestamp = try await Extraction.extractSignatureTimestamp(fromJS: js)
            return _signatureTimestamp
        }
    }
    
    var ytcfg: Extraction.YtCfg {
        get async throws {
            if let cached = _ytcfg {
                return cached
            }
            
            _ytcfg = try await Extraction.extractYtCfg(from: watchHTML)
            return _ytcfg!
        }
    }
    
    /// Interface to query both adaptive (DASH) and progressive streams.
    /// Returns a list of streams if they have been initialized.
    /// If the streams have not been initialized, finds all relevant streams and initializes them.
    public var streams: [Stream] {
        get async throws {
            if let cached = _fmtStreams {
                return cached
            }
            
            let result = try await Task.retry(with: methods) { method in
                switch method {
#if canImport(JavaScriptCore)
                case .local:
                    if self.audioOnlyM4AIsSufficient,
                       let fastStreams = try await self.extractAudioFirstLocalStreams() {
                        return fastStreams
                    }

                    try await self.checkAvailability()
                    let allStreamingData = try await self.streamingData
                    let videoInfos = try await self.videoInfos
                    
                    var streams = [Stream]()
                    var existingITags = Set<Int>()
                    
                    func process(streamingData: InnerTube.StreamingData, videoInfo: InnerTube.VideoInfo) async throws {
                        
                        var streamManifest = Extraction.applyDescrambler(streamData: streamingData)
                        
                        if Extraction.needsSignatureSolving(streamManifest: streamManifest) {
                            do {
                                try await Extraction.applySignature(streamManifest: &streamManifest, videoInfo: videoInfo, js: js)
                            } catch is CancellationError {
                                // Cancellation is not a stale-JS failure — propagate it
                                // immediately instead of clearing the cache and retrying.
                                throw CancellationError()
                            } catch {
                                // to force an update to the js file, invalidate the cached js and retry once
                                if let currentURL = _jsURL {
                                    await PlayerResourceCache.shared.invalidatePlayerJS(for: currentURL)
                                }
                                _js = nil
                                _jsURL = nil
                                try await Extraction.applySignature(streamManifest: &streamManifest, videoInfo: videoInfo, js: js)
                            }
                        }
                        
                        // filter out dubbed audio tracks
                        streamManifest = Extraction.filterOutDubbedAudio(streamManifest: streamManifest)
                        
                        let newStreams = streamManifest.compactMap { try? Stream(format: $0) }
                        
                        // make sure only one stream per itag exists
                        for stream in newStreams {
                            if existingITags.insert(stream.itag.itag).inserted {
                                streams.append(stream)
                            }
                        }
                    }
                    
                    for (streamingData, videoInfo) in zip(allStreamingData, videoInfos) {
                        try await process(streamingData: streamingData, videoInfo: videoInfo)
                    }
                    
                    // if no progressive (audio+video) tracks were found, try to do one more call to maybe get them
                    if !streams.contains(where: { $0.includesVideoAndAudioTrack }) {
                        let hasSufficientAudio = audioOnlyM4AIsSufficient
                            && streams.filterAudioOnly().contains {
                                $0.isNativelyPlayable && $0.fileExtension == .m4a
                            }

                        if !hasSufficientAudio,
                           let videoInfo = try? await loadAdditionalVideoInfos(forClient: .mediaConnectFrontend),
                           let streamingData = videoInfo.streamingData {
                            os_log("Found no progressive streams. Called mediaConnectFrontend client to get additional video infos", log: log, type: .info)
                            try await process(streamingData: streamingData, videoInfo: videoInfo)
                        }
                    }
                    
                    return streams
#endif
                    
                case .remote(let serverURL):
                    try await self.checkAvailability()
                    let remoteClient = RemoteYouTubeClient(serverURL: serverURL)
                    let remoteStreams = try await remoteClient.extractStreams(forVideoID: videoID)
                    
                    return remoteStreams.compactMap { try? Stream(remoteStream: $0) }
                }
            }
            
            _fmtStreams = result
            return result
        }
    }

#if canImport(JavaScriptCore)
    private static func isBotOrRateLimitReason(_ reason: String) -> Bool {
        let lower = reason.lowercased()
        return lower.contains("not a bot")
            || lower.contains("unusual traffic")
            || lower.contains("too many requests")
            || lower.contains("rate limit")
    }

    private func validatePlayerPlayability(
        _ status: InnerTube.VideoInfo.PlayabilityStatus?,
        hasHLS: Bool
    ) throws {
        guard let rawStatus = status?.status?.uppercased() else { return }
        let reason = status?.reason ?? ""
        let lowerReason = reason.lowercased()

        switch rawStatus {
        case "OK":
            return
        case "ERROR":
            throw YouTubeKitError.videoUnavailable
        case "UNPLAYABLE":
            if lowerReason.contains("members-only") {
                throw YouTubeKitError.membersOnly
            }
            if lowerReason.contains("in your country") {
                throw YouTubeKitError.videoRegionBlocked
            }
            _ageRestricted = false
            throw YouTubeKitError.videoAgeRestricted
        case "LOGIN_REQUIRED":
            if lowerReason.hasPrefix("this is a private video") || lowerReason.hasPrefix("this video is private") {
                throw YouTubeKitError.videoPrivate
            }
            if Self.isBotOrRateLimitReason(reason) {
                throw YouTubeKitError.rateLimited
            }
            if lowerReason.contains("confirm your age")
                || lowerReason.contains("age-restricted")
                || lowerReason.contains("inappropriate for some users") {
                _ageRestricted = true
                throw YouTubeKitError.videoAgeRestricted
            }
            _ageRestricted = false
            throw YouTubeKitError.videoAgeRestricted
        case "LIVE_STREAM":
            if !hasHLS {
                throw YouTubeKitError.liveStreamError
            }
        default:
            return
        }
    }

    /// Audio-first fast path: resolves via `.visionOS` InnerTube using a session-cached
    /// `visitorData` token (0 `/watch` HTML scrapes, 0 `.web` requests, 0 `base.js` downloads
    /// when unciphered M4A/HLS streams are returned). Falls back only on non-rate-limit format gaps.
    private func extractAudioFirstLocalStreams() async throws -> [Stream]? {
        var visitorSession = try await PlayerResourceCache.shared.visitorSession(session: session)

        func callVisionOS(visitorData: String) async throws -> InnerTube.VideoInfo {
            let cfg = Extraction.YtCfg(
                VISITOR_DATA: visitorData,
                INNERTUBE_CONTEXT: nil,
                WEB_PLAYER_CONTEXT_CONFIGS: nil
            )
            let innertube = InnerTube(
                client: .visionOS,
                signatureTimestamp: nil,
                ytcfg: cfg,
                useOAuth: useOAuth,
                allowCache: allowOAuthCache,
                session: session
            )
            return try await innertube.player(videoID: videoID)
        }

        var response = try await callVisionOS(visitorData: visitorSession.visitorData)

        if response.playabilityStatus?.status?.uppercased() == "LOGIN_REQUIRED",
           Self.isBotOrRateLimitReason(response.playabilityStatus?.reason ?? ""),
           let refreshed = try await PlayerResourceCache.shared.refreshStaleVisitorSessionIfEligible(
               previous: visitorSession,
               session: session
           ) {
            visitorSession = refreshed
            response = try await callVisionOS(visitorData: visitorSession.visitorData)
        }

        try validatePlayerPlayability(
            response.playabilityStatus,
            hasHLS: response.streamingData?.hlsManifestUrl != nil
        )

        if let updatedVisitor = response.responseContext?.visitorData, !updatedVisitor.isEmpty {
            await PlayerResourceCache.shared.recordVisitorData(updatedVisitor)
        }

        guard response.videoDetails?.videoId == videoID,
              let streamingData = response.streamingData else {
            return nil
        }

        var streamManifest = Extraction.applyDescrambler(streamData: streamingData)
        if Extraction.needsSignatureSolving(streamManifest: streamManifest) {
            return nil
        }

        streamManifest = Extraction.filterOutDubbedAudio(streamManifest: streamManifest)
        var existingITags = Set<Int>()
        var streams = [Stream]()
        for stream in streamManifest.compactMap({ try? Stream(format: $0) }) {
            if existingITags.insert(stream.itag.itag).inserted {
                streams.append(stream)
            }
        }

        let hasNativeAudio = streams.filterAudioOnly().contains {
            $0.isNativelyPlayable && $0.fileExtension == .m4a
        }
        guard hasNativeAudio else {
            return nil
        }

        _videoInfos = [response]
        return streams
    }
#endif
    
    /// Returns a list of live streams - currently only HLS supported
    /// - Note: Currently doesn't respect `method` set. It always uses `.local`
    public var livestreams: [Livestream] {
        get async throws {
            var livestreams = [Livestream]()
            let hlsURLs = try await streamingData.compactMap { $0.hlsManifestUrl }.compactMap { URL(string: $0) }
            livestreams.append(contentsOf: hlsURLs.map { Livestream(url: $0, streamType: .hls) })
            return livestreams
        }
    }

    /// streaming data from video info
    var streamingData: [InnerTube.StreamingData] {
        get async throws {
            let streamingData = try await videoInfos.compactMap { $0.streamingData }
            if !streamingData.isEmpty {
                return streamingData
            } else {
                do {
                    let videoInfo = try await loadAdditionalVideoInfos(forClient: .webEmbed)
                    if let streamingData = videoInfo.streamingData {
                        _videoInfos = [videoInfo]
                        return [streamingData]
                    }
                } catch YouTubeKitError.rateLimited {
                    throw YouTubeKitError.rateLimited
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    // Fall through to age-gate check for non-rate-limit errors.
                }

                try await bypassAgeGate()
                let streamingData = try await videoInfos.compactMap { $0.streamingData }
                if !streamingData.isEmpty {
                    return streamingData
                } else {
                    throw YouTubeKitError.extractError
                }
            }
        }
    }

    /// Caption tracks already decoded from prior InnerTube `/player` responses for this instance.
    /// Never performs any network request.
    public var cachedCaptionTracks: [YouTubeCaptionTrack] {
        guard let cached = _videoInfos else { return [] }
        var seen = Set<String>()
        var tracks: [YouTubeCaptionTrack] = []
        for info in cached {
            guard let rawTracks = info.captions?.playerCaptionsTracklistRenderer?.captionTracks else { continue }
            for raw in rawTracks {
                guard let track = raw.toPublicTrack() else { continue }
                let dedupeKey = "\(track.languageCode)|\(track.isAutoGenerated)|\(track.vssID ?? track.baseURL.absoluteString)"
                if seen.insert(dedupeKey).inserted {
                    tracks.append(track)
                }
            }
        }
        return tracks
    }

    /// Video details from video info.
    var videoDetails: [InnerTube.VideoInfo.VideoDetails] {
        get async throws {
            try await videoInfos.compactMap { $0.videoDetails }
        }
    }
    
    var videoInfos: [InnerTube.VideoInfo] {
        get async throws {
            if let cached = _videoInfos {
                return cached
            }
            
            // try extracting video infos from watch html directly as well
            let watchVideoInfoTask = Task<InnerTube.VideoInfo?, Never> { [log] in
                do {
                    return nil //try await Extraction.getVideoInfo(fromHTML: watchHTML)  // (temporarily disabled)
                } catch let error {
                    os_log("Couldn't extract video info from main watch html: %{public}@", log: log, type: .debug, error.localizedDescription)
                    return nil
                }
            }

            let signatureTimestamp = try await signatureTimestamp
            let ytcfg = try await ytcfg

            var videoInfos = [InnerTube.VideoInfo]()
            var errors = [Error]()

            let clients: [InnerTube.ClientType] = audioOnlyM4AIsSufficient ? [.web] : [.visionOS, .web]
            for client in clients {
                let innertube = InnerTube(client: client, signatureTimestamp: signatureTimestamp, ytcfg: ytcfg, useOAuth: useOAuth, allowCache: allowOAuthCache, session: session)
                do {
                    let innertubeResponse = try await innertube.player(videoID: videoID)
                    if innertubeResponse.videoDetails?.videoId == videoID {
                        videoInfos.append(innertubeResponse)
                        if audioOnlyM4AIsSufficient, innertubeResponse.streamingData != nil {
                            break
                        }
                    } else {
                        os_log("Skipping player response from %{public}@ client. Got player response for %{public}@ instead of %{public}@", log: log, type: .info, client.rawValue, innertubeResponse.videoDetails?.videoId ?? "nil", videoID)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch YouTubeKitError.rateLimited {
                    throw YouTubeKitError.rateLimited
                } catch let error {
                    errors.append(error)
                }
            }
            
            // append potentially extracted video info (with least priority)
            if let watchVideoInfo = await watchVideoInfoTask.value,
               watchVideoInfo.videoDetails?.videoId == videoID {
                videoInfos.append(watchVideoInfo)
            }
            
            if videoInfos.isEmpty {
                throw errors.first ?? YouTubeKitError.extractError
            }
            
            _videoInfos = videoInfos
            return videoInfos
        }
    }
    
    private func loadAdditionalVideoInfos(forClient client: InnerTube.ClientType) async throws -> InnerTube.VideoInfo {
        let signatureTimestamp = try await signatureTimestamp
        let ytcfg = if client == .webEmbed {
            try await Extraction.extractYtCfg(from: embedHTML)
        } else {
            try await ytcfg
        }
        let innertube = InnerTube(client: client, signatureTimestamp: signatureTimestamp, ytcfg: ytcfg, useOAuth: useOAuth, allowCache: allowOAuthCache, session: session)
        let videoInfo = try await innertube.player(videoID: videoID)
        
        // ignore if incorrect videoID
        if videoInfo.videoDetails?.videoId != videoID {
            os_log("Skipping player response from %{public}@ client. Got player response for %{public}@ instead of %{public}@", log: log, type: .info, client.rawValue, videoInfo.videoDetails?.videoId ?? "nil", videoID)
            throw YouTubeKitError.extractError
        }
        
        return videoInfo
    }
    
    private func bypassAgeGate() async throws {
        let signatureTimestamp = try await signatureTimestamp
        let ytcfg = try await ytcfg
        let innertube = InnerTube(client: .webCreator, signatureTimestamp: signatureTimestamp, ytcfg: ytcfg, useOAuth: useOAuth, allowCache: allowOAuthCache, session: session)
        let innertubeResponse = try await innertube.player(videoID: videoID)

        if innertubeResponse.playabilityStatus?.status == "UNPLAYABLE" || innertubeResponse.playabilityStatus?.status == "LOGIN_REQUIRED" {
            if Self.isBotOrRateLimitReason(innertubeResponse.playabilityStatus?.reason ?? "") {
                throw YouTubeKitError.rateLimited
            }
            throw YouTubeKitError.videoAgeRestricted
        }

        if innertubeResponse.videoDetails?.videoId != videoID {
            os_log("Skipping player response from webCreator client. Got player response for %{public}@ instead of %{public}@", log: log, type: .info, innertubeResponse.videoDetails?.videoId ?? "nil", videoID)
            throw YouTubeKitError.extractError
        }

        _videoInfos = [innertubeResponse]
    }
    
    /// Interface to query both adaptive (DASH) and progressive streams.
    /*public var streams: StreamQuery {
        get async throws {
            //try await checkAvailability()
            return StreamQuery(fmtStreams: try await fmtStreams)
        }
    }*/
    
}
