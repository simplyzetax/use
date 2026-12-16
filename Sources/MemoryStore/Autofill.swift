import Foundation
import PDFKit
import Darwin

/// A path URL can retain its original spelling across a Finder rename.
/// Keep an event-only descriptor for the single example until the user returns.
public final class RenameExample {
    private let descriptor: Int32
    public init?(_ file: FillFile) {
        let fd = open(file.url.path, O_EVTONLY | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        descriptor = fd
    }
    deinit { close(descriptor) }
    public var currentURL: URL? {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        return path.withUnsafeMutableBufferPointer { buffer in
            guard let base = buffer.baseAddress, fcntl(descriptor, F_GETPATH, base) == 0 else { return nil }
            return URL(fileURLWithFileSystemRepresentation: base, isDirectory: false, relativeTo: nil)
        }
    }
}

/// A snapshot binds the preview to the actual selected file. Revalidate it
/// before moving, including for undo, rather than trusting a reusable path.
public struct FillFile: Identifiable, Sendable {
    public let url: URL
    public let id: String
    public let date: Date
    public let size: Int
    public let fields: [String: String]

    public init(_ url: URL, readPDF: Bool = false) throws {
        // URLResourceValues can return metadata cached by the preview.
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attrs[.type] as? FileAttributeType == .typeRegular,
              let date = attrs[.modificationDate] as? Date, let size = (attrs[.size] as? NSNumber)?.intValue
        else { throw FillError.invalid(url.lastPathComponent) }
        guard let volume = attrs[.systemNumber], let inode = attrs[.systemFileNumber] else { throw FillError.invalid(url.lastPathComponent) }
        self.id = "\(volume)-\(inode)"
        self.date = date
        self.size = size
        self.url = url
        if readPDF, url.pathExtension.lowercased() == "pdf", size <= 30_000_000,
           let document = PDFDocument(url: url), !document.isLocked {
            fields = Self.invoiceFields((0..<min(3,document.pageCount)).compactMap { document.page(at: $0)?.string }.joined(separator: "\n"))
        } else { fields = [:] }
    }

    public static func invoiceFields(_ text: String) -> [String: String] {
        let patterns = [
            "invoiceDate": #"(?im)^\h*(?:Rechnungsdatum|invoice date|Datum)\h*:?\h*(\d{4}-\d{2}-\d{2}|\d{1,2}[./-]\d{1,2}[./-]\d{4})"#,
            "company": #"(?im)^\h*(?:(?:Firma|Absender|Company|Supplier|Vendor)\h*:\h*([^\r\n]{1,70})|([^\r\n]{1,60}\h+(?:GmbH|AG|UG|Ltd\.?|Inc\.?)))\h*$"#,
            "amount": #"(?im)^\h*(?:Gesamtbetrag|Endbetrag|Gesamt|Total|Amount due)\h*:?\h*(?:EUR|€|\$)?\h*([0-9][0-9,.]*[.,][0-9]{2})\b"#
        ]
        var result: [String: String] = [:]
        for (key, pattern) in patterns {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let matches = regex.matches(in: text, range: NSRange(text.startIndex..., in: text))
            let values = Set(matches.compactMap { match -> String? in
                for i in 1..<match.numberOfRanges {
                    if let range = Range(match.range(at: i), in: text) {
                        return String(text[range]).trimmingCharacters(in: .whitespaces)
                            .replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
                    }
                }
                return nil
            })
            if values.count == 1 { result[key] = values.first }
        }
        return result
    }

    public func learnedRename(at destination: URL) throws -> String {
        let renamed = try FillFile(destination)
        guard destination.deletingLastPathComponent().resolvingSymlinksInPath().path == url.deletingLastPathComponent().resolvingSymlinksInPath().path,
              !FileManager.default.fileExists(atPath: url.path), renamed.id == id,
              renamed.date == date, renamed.size == size, url.pathExtension == destination.pathExtension else {
            throw FillError.conflict(destination.lastPathComponent)
        }
        return infer(example: destination.deletingPathExtension().lastPathComponent)
    }

    public func values(index: Int) -> [String: String] {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        var fields = fields
        fields["name"] = url.deletingPathExtension().lastPathComponent
        fields["date"] = formatter.string(from: date)
        fields["n"] = String(format: "%02d", index + 1)
        return fields
    }

    public func infer(example: String) -> String {
        var pattern = example
        for (key,value) in values(index: 0).sorted(by: { $0.value.count > $1.value.count }) where value.count > 1 {
            if key == "n" {
                if pattern.hasSuffix(value) && !pattern.hasSuffix("}" + value) && pattern.dropLast(value.count).last?.isNumber != true {
                    pattern = String(pattern.dropLast(value.count)) + "{n}"
                }
            } else if !value.contains("{") && !value.contains("}") {
                pattern = pattern.replacingOccurrences(of: value, with: "{\(key)}")
            }
        }
        return pattern
    }

    public func destination(_ pattern: String, index: Int) throws -> URL {
        let values = values(index: index)
        // Expand only tokens in the original template (file contents are data).
        let regex = try NSRegularExpression(pattern: #"\{([^{}]*)\}"#)
        var name = pattern
        for match in regex.matches(in: pattern, range: NSRange(pattern.startIndex..., in: pattern)).reversed() {
            guard let key = Range(match.range(at: 1), in: pattern), let value = values[String(pattern[key])],
                  let range = Range(match.range, in: name) else { throw FillError.invalid(url.lastPathComponent) }
            name.replaceSubrange(range, with: value)
        }
        if !url.pathExtension.isEmpty { name += "." + url.pathExtension }
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/"), !name.contains(":"),
              name.utf8.count <= 255, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { throw FillError.invalid(name) }
        return url.deletingLastPathComponent().appendingPathComponent(name, isDirectory: false)
    }
}

public enum FillError: LocalizedError {
    case invalid(String), conflict(String), partial([String])
    public var errorDescription: String? {
        switch self {
        case .invalid(let name): return "Missing field or invalid file name · \(name)"
        case .conflict(let name): return "Changed file or name already taken · \(name)"
        case .partial(let names): return "Could not roll back · \(names.joined(separator: ", "))"
        }
    }
}

public struct RenameBatch: Sendable {
    public struct Move: Sendable {
        public let file: FillFile
        public let to: URL
    }
    public let moves: [Move]

    public init(files: [FillFile], pattern: String, hasExample: Bool = false) throws {
        moves = try files.enumerated().dropFirst(hasExample ? 1 : 0).map { Move(file: $1, to: try $1.destination(pattern, index: $0)) }
            .filter { $0.file.url != $0.to }
        try check()
    }

    private init(moves: [Move]) { self.moves = moves }

    private func check() throws {
        var names = Set<String>()
        var identities = Set<String>()
        for move in moves {
            let current = try FillFile(move.file.url)
            guard identities.insert(current.id).inserted, current.id == move.file.id, current.size == move.file.size, current.date == move.file.date,
                  names.insert(move.to.path.lowercased()).inserted,
                  !FileManager.default.fileExists(atPath: move.to.path) else { throw FillError.conflict(move.to.lastPathComponent) }
        }
    }

    public func apply() throws -> RenameBatch {
        try check()
        var completed: [Move] = []
        do {
            for move in moves {
                try FileManager.default.moveItem(at: move.file.url, to: move.to)
                completed.append(move)
            }
            return try RenameBatch(moves: completed.reversed().map {
                let current = try FillFile($0.to)
                guard current.id == $0.file.id else { throw FillError.conflict($0.to.lastPathComponent) }
                return Move(file: current, to: $0.file.url)
            })
        } catch {
            var failed: [String] = []
            for move in completed.reversed() {
                do {
                    guard try FillFile(move.to).id == move.file.id else { throw FillError.conflict(move.to.path) }
                    try FileManager.default.moveItem(at: move.to, to: move.file.url)
                } catch { failed.append(move.to.lastPathComponent) }
            }
            if !failed.isEmpty { throw FillError.partial(failed) }
            throw error
        }
    }
}
