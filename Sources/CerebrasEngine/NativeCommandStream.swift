import Foundation

/// Incremental recognizer for {"commands":["…", "…"]}. Only a delimiter
/// following a complete string commits it. Escapes are decoded by JSONDecoder.
public struct NativeCommandStream: Sendable {
    private enum State { case start, key, colon, array, value, string, escape, delimiter, closed, invalid }
    private var state = State.start
    private var bytes: [UInt8] = []
    private var pending = ""
    public private(set) var emitted: [String] = []
    public init() {}

    static func command(_ raw: String) -> String? {
        let line = raw.trimmingCharacters(in: .whitespaces)
        guard line.contains(where: \.isNewline) else { return line }
        guard line.lowercased().hasPrefix("done ") else { return nil }
        return line.split(omittingEmptySubsequences:false, whereSeparator:\.isNewline).joined(separator:"\\n")
    }

    public mutating func feed(_ fragment: String) -> [String] {
        let start = emitted.count
        for b in fragment.utf8 {
            // Whitespace inside a quoted key is significant. Never stream a
            // command that the final JSON lookup would reject.
            let inString = state == .string || state == .escape || (state == .key && !bytes.isEmpty)
            if !inString && [9,10,13,32].contains(b) { continue }
            switch state {
            case .start: state = b == 123 ? .key : .invalid
            case .key:
                bytes.append(b)
                if bytes.count == 10 {
                    state = String(decoding: bytes, as: UTF8.self) == "\"commands\"" ? .colon : .invalid
                    bytes.removeAll()
                }
            case .colon: state = b == 58 ? .array : .invalid
            case .array: state = b == 91 ? .value : .invalid
            case .value:
                guard b == 34 else { state = .invalid; continue }
                state = .string
                bytes = [b]
            case .escape: bytes.append(b); state = .string
            case .string:
                bytes.append(b)
                if b == 92 { state = .escape }
                if b == 34 {
                    guard let text = try? JSONDecoder().decode(String.self, from: Data(bytes)),
                          let command = Self.command(text) else { state = .invalid; continue }
                    pending = command
                    state = .delimiter
                }
            case .delimiter:
                guard b == 44 || b == 93 else { state = .invalid; continue }
                if !pending.isEmpty { emitted.append(pending) }
                state = b == 44 ? .value : .closed
            case .closed, .invalid: break
            }
        }
        return Array(emitted.dropFirst(start))
    }
}
