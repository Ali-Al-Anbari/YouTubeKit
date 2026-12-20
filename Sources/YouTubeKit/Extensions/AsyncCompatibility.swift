//
//  AsyncCompatibility.swift
//  YouTubeKit
//
//  Created by Alexander Eichhorn on 14.12.21.
//

import Foundation

/// Thread-safe box allowing `withTaskCancellationHandler` to cancel a `URLSessionDataTask`
/// on pre-iOS 15 platforms without data races.
private final class CancellableDataTaskBox: @unchecked Sendable {
    private let lock = NSLock()
    private var task: URLSessionDataTask?
    private var isCancelled = false

    func store(_ task: URLSessionDataTask) {
        lock.lock()
        let shouldCancel = isCancelled
        self.task = task
        lock.unlock()
        if shouldCancel {
            task.cancel()
        }
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        let active = task
        lock.unlock()
        active?.cancel()
    }
}

/// Backward compatibility of iOS 15 URLSession async function for older versions.
/// On iOS 15+/macOS 12+, delegates directly to Foundation's native cancellation-aware
/// `URLSession.data(..., delegate: nil)` so cancelling a Swift `Task` aborts the
/// underlying `URLSessionDataTask` immediately.
@available(iOS 13.0, watchOS 6.0, tvOS 13.0, macOS 10.15, *)
extension URLSession {

    func data(from url: URL) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        if #available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *) {
            do {
                return try await data(from: url, delegate: nil)
            } catch let error as URLError where error.code == .cancelled && Task.isCancelled {
                throw CancellationError()
            }
        }
        return try await legacyCancellableData(for: URLRequest(url: url))
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try Task.checkCancellation()
        if #available(iOS 15.0, macOS 12.0, tvOS 15.0, watchOS 8.0, *) {
            do {
                return try await data(for: request, delegate: nil)
            } catch let error as URLError where error.code == .cancelled && Task.isCancelled {
                throw CancellationError()
            }
        }
        return try await legacyCancellableData(for: request)
    }

    private func legacyCancellableData(for request: URLRequest) async throws -> (Data, URLResponse) {
        let box = CancellableDataTaskBox()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let task = dataTask(with: request) { data, response, error in
                    if let urlError = error as? URLError, urlError.code == .cancelled, Task.isCancelled {
                        return continuation.resume(throwing: CancellationError())
                    }
                    guard let data = data, let response = response else {
                        let error = error ?? URLError(.unknown)
                        return continuation.resume(throwing: error)
                    }
                    continuation.resume(returning: (data, response))
                }
                box.store(task)
                task.resume()
            }
        } onCancel: {
            box.cancel()
        }
    }

}
