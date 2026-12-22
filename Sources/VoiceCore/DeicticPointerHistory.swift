import CoreGraphics
import Foundation

/// 6-second temporal ring buffer binding physical pointer positions (and optional AX element
/// labels) to exact timestamps so spoken deictic words ("this", "that", "here", "there",
/// "das", "dieses", "hier", "dort") resolve to where the user pointed *at that syllable*,
/// even if they moved their mouse away before finishing the sentence!
public final class DeicticPointerHistory: @unchecked Sendable {
    public struct Sample: Sendable, Equatable {
        public let timestamp: Double
        public let desktopPoint: CGPoint
        public let elementSummary: String?

        public init(timestamp: Double, desktopPoint: CGPoint, elementSummary: String? = nil) {
            self.timestamp = timestamp
            self.desktopPoint = desktopPoint
            self.elementSummary = elementSummary
        }
    }

    public struct Anchor: Sendable, Equatable {
        public let word: String
        public let desktopPoint: CGPoint
        public let elementSummary: String?
        public let ageSeconds: Double
    }

    private let lock = NSLock()
    private var samples: [Sample] = []
    private let retentionSeconds: Double = 8.0
    private let maxSamples: Int = 240

    private static let deicticWords: Set<String> = [
        "this", "that", "here", "there", "these", "those",
        "das", "dies", "dieses", "diesen", "dieser", "diese", "hier", "dort", "da",
    ]

    public init() {}

    public func record(point: CGPoint, at timestamp: Double = ProcessInfo.processInfo.systemUptime, elementSummary: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        // Coalesce ultra-dense samples (<35 ms apart with <4 pt movement)
        if let last = samples.last,
           (timestamp - last.timestamp) < 0.035,
           hypot(point.x - last.desktopPoint.x, point.y - last.desktopPoint.y) < 4.0
        {
            if last.elementSummary == nil, let elementSummary {
                samples[samples.count - 1] = Sample(timestamp: timestamp, desktopPoint: point, elementSummary: elementSummary)
            }
            return
        }
        samples.append(Sample(timestamp: timestamp, desktopPoint: point, elementSummary: elementSummary))
        let cutoff = timestamp - retentionSeconds
        if let firstValid = samples.firstIndex(where: { $0.timestamp >= cutoff }), firstValid > 0 {
            samples.removeFirst(firstValid)
        }
        if samples.count > maxSamples {
            samples.removeFirst(samples.count - maxSamples)
        }
    }

    public func nearestSample(to timestamp: Double) -> Sample? {
        lock.lock()
        let snapshot = samples
        lock.unlock()
        guard !snapshot.isEmpty else { return nil }
        return snapshot.min(by: { abs($0.timestamp - timestamp) < abs($1.timestamp - timestamp) })
    }

    /// Resolves deictic words in a spoken utterance spanning `[utteranceStart, utteranceEnd]`
    /// by interpolating each deictic word's character offset across the utterance duration
    /// and matching the closest recorded pointer sample!
    public func resolveAnchors(
        in utterance: String,
        utteranceStart: Double,
        utteranceEnd: Double
    ) -> [Anchor] {
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, utteranceEnd >= utteranceStart else { return [] }
        let totalChars = max(1, trimmed.count)
        let duration = max(0.15, utteranceEnd - utteranceStart)

        var anchors: [Anchor] = []
        var cursor = trimmed.startIndex
        var charOffset = 0
        while cursor < trimmed.endIndex {
            // Skip non-letters
            while cursor < trimmed.endIndex && !trimmed[cursor].isLetter {
                cursor = trimmed.index(after: cursor)
                charOffset += 1
            }
            let wordStart = cursor
            let startOffset = charOffset
            while cursor < trimmed.endIndex && trimmed[cursor].isLetter {
                cursor = trimmed.index(after: cursor)
                charOffset += 1
            }
            guard wordStart < cursor else { break }
            let rawWord = String(trimmed[wordStart..<cursor])
            let lower = rawWord.lowercased()
            guard Self.deicticWords.contains(lower) else { continue }

            let midFraction = (Double(startOffset) + Double(rawWord.count) * 0.5) / Double(totalChars)
            let wordTime = utteranceStart + duration * midFraction
            if let sample = nearestSample(to: wordTime), abs(sample.timestamp - wordTime) <= 2.5 {
                // Deduplicate identical consecutive anchor points with same word
                if let prev = anchors.last,
                   prev.word.lowercased() == lower,
                   hypot(prev.desktopPoint.x - sample.desktopPoint.x, prev.desktopPoint.y - sample.desktopPoint.y) < 16.0
                {
                    continue
                }
                anchors.append(Anchor(
                    word: rawWord,
                    desktopPoint: sample.desktopPoint,
                    elementSummary: sample.elementSummary,
                    ageSeconds: max(0, utteranceEnd - sample.timestamp)
                ))
                if anchors.count >= 4 { break }
            }
        }
        return anchors
    }

    public func clear() {
        lock.withLock { samples.removeAll() }
    }
}
