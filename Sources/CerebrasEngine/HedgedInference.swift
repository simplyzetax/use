import Foundation

/// Tail-latency hedged request racer ("The Tail at Scale" for VLM SSE streams).
///
/// Launches the primary request immediately. If no HTTP 2xx response headers arrive
/// within `hedgeDelayMs`, fires a backup hedged request in parallel (e.g. unpinned
/// OpenRouter latency route). Whichever stream responds with HTTP 2xx first wins
/// immediately and cancels the slower in-flight request!
public enum HedgedStreamRace {
    public struct Winner: Sendable {
        public let bytes: URLSession.AsyncBytes
        public let response: HTTPURLResponse
        public let usedHedge: Bool
    }

    public static func open(
        session: URLSession,
        primary: URLRequest,
        hedgeDelayMs: Int,
        makeHedge: @escaping @Sendable () -> URLRequest?
    ) async throws -> Winner {
        guard hedgeDelayMs > 0 else {
            let (bytes, response) = try await session.bytes(for: primary)
            guard let http = response as? HTTPURLResponse else {
                throw EngineError.malformedStream("Non-HTTP response.")
            }
            return Winner(bytes: bytes, response: http, usedHedge: false)
        }

        enum AttemptOutcome {
            case success(Winner)
            case httpFailure(URLSession.AsyncBytes, HTTPURLResponse, usedHedge: Bool)
            case error(Error, usedHedge: Bool)
        }

        return try await withTaskCancellationHandler {
            try await withThrowingTaskGroup(of: AttemptOutcome.self) { group in
                group.addTask {
                    do {
                        let (bytes, response) = try await session.bytes(for: primary)
                        guard let http = response as? HTTPURLResponse else {
                            return .error(EngineError.malformedStream("Non-HTTP response."), usedHedge: false)
                        }
                        if (200..<300).contains(http.statusCode) {
                            return .success(Winner(bytes: bytes, response: http, usedHedge: false))
                        }
                        return .httpFailure(bytes, http, usedHedge: false)
                    } catch {
                        return .error(error, usedHedge: false)
                    }
                }

                group.addTask {
                    do {
                        try await Task.sleep(for: .milliseconds(hedgeDelayMs))
                    } catch {
                        return .error(error, usedHedge: true)
                    }
                    guard !Task.isCancelled, let backup = makeHedge() else {
                        return .error(CancellationError(), usedHedge: true)
                    }
                    do {
                        let (bytes, response) = try await session.bytes(for: backup)
                        guard let http = response as? HTTPURLResponse else {
                            return .error(EngineError.malformedStream("Non-HTTP response."), usedHedge: true)
                        }
                        if (200..<300).contains(http.statusCode) {
                            return .success(Winner(bytes: bytes, response: http, usedHedge: true))
                        }
                        return .httpFailure(bytes, http, usedHedge: true)
                    } catch {
                        return .error(error, usedHedge: true)
                    }
                }

                var fallbackHTTP: (URLSession.AsyncBytes, HTTPURLResponse, Bool)?
                var lastError: Error?
                for try await outcome in group {
                    switch outcome {
                    case let .success(winner):
                        group.cancelAll()
                        return winner
                    case let .httpFailure(bytes, http, usedHedge):
                        // If primary already failed with HTTP error, prefer surfacing it once backup also fails (or immediately if no hedge).
                        if fallbackHTTP == nil || !usedHedge {
                            fallbackHTTP = (bytes, http, usedHedge)
                        }
                    case let .error(err, usedHedge):
                        if !(err is CancellationError) && (!usedHedge || lastError == nil) {
                            lastError = err
                        }
                    }
                }
                if let fallbackHTTP {
                    return Winner(bytes: fallbackHTTP.0, response: fallbackHTTP.1, usedHedge: fallbackHTTP.2)
                }
                throw lastError ?? EngineError.cancelled
            }
        } onCancel: {}
    }
}
