import CoreGraphics
import Foundation

/// Parses a streaming token feed (e.g. Cerebras SSE chunks at ~2,000 tok/s) into
/// Skydive-style `begin` -> `delta` -> `ready` -> `cancelled` command updates.
///
/// Key speedup: as soon as a `text ` prefix is observed, every subsequent token chunk
/// is emitted immediately as `.delta(appendText:)` so the OS types in real time while
/// the model is still decoding!
public final class StreamingCommandParser: @unchecked Sendable {
    private var lineBuffer: String = ""
    private var activeTextCommandID: String?
    private var accumulatedText: String = ""
    private var activeDoneCommandID: String?
    private var accumulatedDoneText: String = ""
    private var activeDoneQuoted: Bool = false
    private var activeInkPreviewID: String?
    private var lastInkPreviewPointCount: Int = 0
    private var prefetchedCursorForCurrentLine: Bool = false
    private var nextCommandNumber: Int = 1
    private var insideCodeFence: Bool = false
    private var insideActionsTag: Bool = false
    private var seenActionsTag: Bool = false
    private var hasTextDeltaEmitted: Bool = false
    private var pendingDSMLInvokeName: String?
    private var pendingDSMLParams: [String: String] = [:]

    public init() {}

    public func reset() {
        lineBuffer.removeAll(keepingCapacity: true)
        activeTextCommandID = nil
        accumulatedText.removeAll(keepingCapacity: true)
        activeDoneCommandID = nil
        accumulatedDoneText.removeAll(keepingCapacity: true)
        activeDoneQuoted = false
        activeInkPreviewID = nil
        lastInkPreviewPointCount = 0
        prefetchedCursorForCurrentLine = false
        insideCodeFence = false
        insideActionsTag = false
        seenActionsTag = false
        hasTextDeltaEmitted = false
        pendingDSMLInvokeName = nil
        pendingDSMLParams.removeAll()
    }

    /// Feed incremental UTF-8 text tokens from SSE. Returns any updates ready for immediate dispatch.
    /// Supports optimistic mid-line streaming for `text`, `done`, `ink`, and speculative cursor pre-flight!
    public func feed(_ chunk: String) -> [StreamingCommandUpdate] {
        var updates: [StreamingCommandUpdate] = []
        guard !chunk.isEmpty else { return updates }

        for ch in chunk {
            if ch == "\r" { continue }
            if ch == "\n" || ch == "\r\n" {
                if let textID = activeTextCommandID {
                    updates.append(StreamingCommandUpdate(
                        commandID: textID,
                        operation: .ready(.text(Self.unwrapSimpleQuotes(accumulatedText)))
                    ))
                    activeTextCommandID = nil
                    accumulatedText.removeAll(keepingCapacity: true)
                    hasTextDeltaEmitted = false
                    lineBuffer.removeAll(keepingCapacity: true)
                } else if let doneID = activeDoneCommandID {
                    let finalSummary = cleanDoneText(accumulatedDoneText, wasQuoted: activeDoneQuoted)
                    updates.append(StreamingCommandUpdate(
                        commandID: doneID,
                        operation: .ready(.done(summary: finalSummary))
                    ))
                    activeDoneCommandID = nil
                    accumulatedDoneText.removeAll(keepingCapacity: true)
                    activeDoneQuoted = false
                    lineBuffer.removeAll(keepingCapacity: true)
                } else {
                    let completed = lineBuffer
                    let reuseInkID = activeInkPreviewID
                    lineBuffer.removeAll(keepingCapacity: true)
                    activeInkPreviewID = nil
                    lastInkPreviewPointCount = 0
                    prefetchedCursorForCurrentLine = false
                    if let parsed = parseCompletedLine(completed, fallbackInkID: reuseInkID) {
                        let cmdID = reuseInkID ?? allocateCommandID()
                        updates.append(StreamingCommandUpdate(commandID: cmdID, operation: .ready(parsed)))
                    }
                }
            } else {
                lineBuffer.append(ch)

                // 1. Live streaming `text ` command (character-by-character OS typing)
                if let textID = activeTextCommandID {
                    accumulatedText.append(ch)
                    updates.append(StreamingCommandUpdate(
                        commandID: textID,
                        operation: .delta(appendText: String(ch))
                    ))
                    hasTextDeltaEmitted = true
                }
                // 2. Live streaming `done "..."` command (instant live answer rendering in Use card!)
                else if let doneID = activeDoneCommandID {
                    accumulatedDoneText.append(ch)
                    if !(activeDoneQuoted && ch == "\"") {
                        updates.append(StreamingCommandUpdate(
                            commandID: doneID,
                            operation: .delta(appendText: String(ch))
                        ))
                    }
                }
                // Transition into live `text ` mode
                else if lineBuffer == "text " {
                    let textID = allocateCommandID()
                    activeTextCommandID = textID
                    accumulatedText.removeAll(keepingCapacity: true)
                    hasTextDeltaEmitted = false
                    updates.append(StreamingCommandUpdate(
                        commandID: textID,
                        operation: .begin(commandType: "text")
                    ))
                }
                // Transition into live `done "` mode
                else if lineBuffer == "done \"" {
                    let doneID = allocateCommandID()
                    activeDoneCommandID = doneID
                    activeDoneQuoted = true
                    accumulatedDoneText.removeAll(keepingCapacity: true)
                    updates.append(StreamingCommandUpdate(
                        commandID: doneID,
                        operation: .begin(commandType: "done")
                    ))
                }
                // 3. Optimistic mid-line streaming on whitespace boundaries (`ink` live strokes & speculative cursor pre-flight!)
                else if ch == " " {
                    let trimmed = lineBuffer.trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix("ink ") {
                        if let previewID = activeInkPreviewID ?? Optional(allocateCommandID()),
                           case let .draw(spec)? = parseCompletedLine(trimmed, fallbackInkID: previewID),
                           spec.kind == .ink,
                           spec.points.count >= 2,
                           spec.points.count > lastInkPreviewPointCount
                        {
                            activeInkPreviewID = previewID
                            lastInkPreviewPointCount = spec.points.count
                            updates.append(StreamingCommandUpdate(
                                commandID: previewID,
                                operation: .previewDrawing(spec)
                            ))
                        }
                    } else if !prefetchedCursorForCurrentLine,
                              (trimmed.hasPrefix("move ") || trimmed.hasPrefix("click "))
                    {
                        if let pt = extractSpeculativeCursorPoint(from: trimmed) {
                            prefetchedCursorForCurrentLine = true
                            updates.append(StreamingCommandUpdate(
                                commandID: "prefetch_\(nextCommandNumber)",
                                operation: .prefetchCursor(pt)
                            ))
                        }
                    }
                }
            }
        }
        return updates
    }

    /// Flush any remaining buffered command at end-of-stream.
    public func finish() -> [StreamingCommandUpdate] {
        defer { lineBuffer.removeAll(keepingCapacity: true) }
        var updates: [StreamingCommandUpdate] = []
        if let textID = activeTextCommandID {
            updates.append(StreamingCommandUpdate(
                commandID: textID,
                operation: .ready(.text(Self.unwrapSimpleQuotes(accumulatedText)))
            ))
            activeTextCommandID = nil
            accumulatedText.removeAll(keepingCapacity: true)
        } else if let doneID = activeDoneCommandID {
            let finalSummary = cleanDoneText(accumulatedDoneText, wasQuoted: activeDoneQuoted)
            updates.append(StreamingCommandUpdate(
                commandID: doneID,
                operation: .ready(.done(summary: finalSummary))
            ))
            activeDoneCommandID = nil
            accumulatedDoneText.removeAll(keepingCapacity: true)
            activeDoneQuoted = false
        } else if !lineBuffer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let leftover = lineBuffer
            let reuseInkID = activeInkPreviewID
            lineBuffer.removeAll(keepingCapacity: true)
            activeInkPreviewID = nil
            lastInkPreviewPointCount = 0
            prefetchedCursorForCurrentLine = false
            if let parsed = parseCompletedLine(leftover, fallbackInkID: reuseInkID) {
                updates.append(StreamingCommandUpdate(commandID: reuseInkID ?? allocateCommandID(), operation: .ready(parsed)))
            }
        }
        return updates
    }

    private func cleanDoneText(_ raw: String, wasQuoted: Bool) -> String {
        var s = raw
        if wasQuoted, s.hasSuffix("\"") {
            s.removeLast()
        }
        return s.replacingOccurrences(of: "\\n", with: "\n")
    }

    private func extractSpeculativeCursorPoint(from line: String) -> CGPoint? {
        let tokens = line.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard tokens.count >= 2 else { return nil }
        for tok in tokens.dropFirst() {
            // Skip relative move tokens (+DX,-DY)
            if tok.hasPrefix("+") || tok.hasPrefix("-") { return nil }
            if let pt = parsePoint(tok) {
                return pt
            }
        }
        return nil
    }

    private func allocateCommandID() -> String {
        defer { nextCommandNumber += 1 }
        return "cmd_\(nextCommandNumber)"
    }

    /// One boundary for history, research summaries and the plain-answer fallback.
    public static func containsToolMarkup(_ text: String) -> Bool {
        let compact = text.filter { $0.unicodeScalars.first?.properties.generalCategory != .format }
        return compact.range(of: #"<\s*/?\s*(?:[|｜]?\s*dsml|target|tool_call[s]?|function_call|invoke|calls|parameter|actions|desktop_actions)\b"#,
                             options: [.regularExpression, .caseInsensitive]) != nil ||
            compact.range(of: #"^\s*\{\s*"(?:commands|tool_calls)"\s*:"#,
                          options: [.regularExpression, .caseInsensitive]) != nil
    }

    // MARK: - Line Grammar Parser

    public func parseCompletedLine(_ rawLine: String, fallbackInkID: String? = nil) -> DesktopAction? {
        // Strip invisible zero-width characters (some models like DeepSeek inject U+200B inside tags)
        let stripped = rawLine
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{200C}", with: "")
            .replacingOccurrences(of: "\u{200D}", with: "")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
        let trimmed = stripped.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return nil }
        // Only accept a complete, single coordinate action inside a target.
        // Never feed arbitrary wrapped text into the permissive click parser.
        if trimmed.lowercased().hasPrefix("<target") {
            guard let m = trimmed.lowercased().wholeMatch(of: #/<target>\s*(click|move)\s+([0-9]{1,5})\s*,\s*([0-9]{1,5})\s*</target>/#),
                  let x = Double(m.2), let y = Double(m.3) else { return nil }
            return m.1 == "click" ? .click(button: .left, count: 1, point: CGPoint(x: x, y: y)) :
                .move(x: x, y: y, relative: false, speed: nil)
        }
        if trimmed.hasPrefix("```") {
            insideCodeFence.toggle()
            return nil
        }
        if trimmed == "<actions>" {
            insideActionsTag = true
            seenActionsTag = true
            return nil
        }
        if trimmed == "</actions>" {
            insideActionsTag = false
            return nil
        }
        if trimmed.hasPrefix("#") || trimmed.hasPrefix("//") {
            return nil
        }

        // Handle DeepSeek DSML / XML tool-call tags (including malformed / space-padded variants)
        let normalizedForTag = trimmed.replacingOccurrences(of: "\u{FF5C}", with: "|")
        let lowerTag = normalizedForTag.lowercased()
        if lowerTag.contains("dsml")
            || lowerTag.hasPrefix("<invoke")
            || lowerTag.hasPrefix("< invoke")
            || lowerTag.hasPrefix("</invoke")
            || lowerTag.hasPrefix("</ invoke")
            || lowerTag.hasPrefix("< /invoke")
            || lowerTag.hasPrefix("< / invoke")
            || lowerTag.hasPrefix("<calls")
            || lowerTag.hasPrefix("</calls")
            || lowerTag.hasPrefix("</ calls")
            || lowerTag.hasPrefix("<parameter")
            || lowerTag.hasPrefix("</parameter")
        {
            return parseDSMLOrXMLTag(normalizedForTag)
        }

        // Split verb & rest
        let parts = trimmed.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
        guard let verbSub = parts.first else { return nil }
        let verb = verbSub.lowercased()
        let rest = parts.count > 1 ? String(parts[1]).trimmingCharacters(in: .whitespaces) : ""

        if let local = LocalCommand.parse(verb, rest) { return .local(local) }

        // Handle compact forms without space (e.g. move100,200, move+10,-20 1500, scroll-300, sleep250)
        if verb.hasPrefix("move"), verb.count > 4 {
            let arg = String(verb.dropFirst(4)) + (rest.isEmpty ? "" : " " + rest)
            return parseMove(arg)
        }
        if verb.hasPrefix("scroll"), verb.count > 6 {
            let arg = String(verb.dropFirst(6)) + (rest.isEmpty ? "" : " " + rest)
            return parseScroll(arg)
        }
        if verb.hasPrefix("sleep"), verb.count > 5, rest.isEmpty {
            let arg = String(verb.dropFirst(5))
            if let ms = Int(arg) { return .sleep(milliseconds: max(0, ms)) }
        }

        switch verb {
        case "move":
            return parseMove(rest) ?? .local(.invalid)
        case "click":
            return parseClick(rest, defaultCount: 1)
        case "click_text", "clicktext":
            return parseClickText(rest, defaultCount: 1)
        case "double_click", "doubleclick", "dblclick":
            return parseClick(rest, defaultCount: 2)
        case "triple_click", "tripleclick":
            return parseClick(rest, defaultCount: 3)
        case "right_click", "rightclick":
            return parseClick(rest.isEmpty ? "right" : "right \(rest)", defaultCount: 1)
        case "drag":
            return parseDrag(rest) ?? .local(.invalid)
        case "scroll":
            return parseScroll(rest) ?? .local(.invalid)
        case "press", "key":
            return parsePress(rest)
        case "hold":
            return parseHold(rest)
        case "release":
            return rest.isEmpty || rest.lowercased() == "all" ? .release : .releaseKey(rest.lowercased())
        case "practice", "rhythm":
            guard let plan = PracticePlan(rest) else { return .local(.invalidTiming) }
            return .rhythm(plan, adapt: verb == "practice")
        case "text", "type":
            return .text(Self.unwrapSimpleQuotes(rest))
        case "hotkey":
            if let hk = SymbolicHotKey(rawValue: rest.lowercased()) {
                return .hotkey(hk)
            }
            return nil
        case "sleep":
            if let ms = Int(rest) { return .sleep(milliseconds: max(0, ms)) }
            return .sleep(milliseconds: 250)
        case "wait":
            if let ms = Int(rest) { return .wait(milliseconds: max(0, ms)) }
            return .wait(milliseconds: 300)
        case "inspect":
            return .inspect
        case "research", "research_then":
            let query = unquote(rest).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty else { return nil }
            return .research(query: query, resume: verb == "research_then")
        case "confirm":
            return parseConfirm(rest)
        case "confirm.cancel":
            return .cancelConfirmation
        case "box", "rect", "fill", "line", "arrow", "circle", "arc", "polyline", "ink", "label", "platter", "card":
            return parseDrawing(kind: verb, rest: rest, fallbackInkID: fallbackInkID)
        case "edit_drawing", "update_drawing", "move_drawing":
            return parseEditDrawing(rest)
        case "expand_drawing", "extend_drawing", "append_drawing":
            return parseExpandDrawing(rest)
        case "remove_drawing", "delete_drawing", "erase_drawing":
            let target = unquote(rest).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !target.isEmpty else { return nil }
            return .removeDrawing(targetID: target)
        case "clear_annotations", "annotations.clear", "clear":
            return .clearAnnotations
        case "vfs_list":
            return .vfs(.list)
        case "vfs_read":
            return parseVFSRead(rest)
        case "vfs_write":
            return parseVFSWrite(rest, append: false)
        case "vfs_append":
            return parseVFSWrite(rest, append: true)
        case "vfs_patch":
            return parseVFSPatch(rest)
        case "vfs_delete", "vfs_rm":
            let p = unquote(rest).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !p.isEmpty else { return nil }
            return .vfs(.delete(path: p))
        case "vfs_search":
            guard !rest.isEmpty else { return nil }
            return .vfs(.search(query: unquote(rest)))
        case "memorize", "remember":
            return parseMemorize(rest)
        case "history_search":
            guard !rest.isEmpty else { return nil }
            return .vfs(.historySearch(query: unquote(rest)))
        case "history_recent":
            let lim = Int(rest.trimmingCharacters(in: .whitespaces)) ?? 8
            return .vfs(.historyRecent(limit: max(1, min(30, lim))))
        case "status":
            return .status(unquote(rest).replacingOccurrences(of: "\\n", with: "\n"))
        case "open_app", "openapp", "launch":
            guard !rest.isEmpty else { return nil }
            return .openApp(unquote(rest))
        case "open_url", "openurl":
            guard !rest.isEmpty else { return nil }
            if let inRange = rest.range(of: " in ", options: .caseInsensitive) {
                let urlPart = unquote(String(rest[..<inRange.lowerBound]).trimmingCharacters(in: .whitespaces))
                let appPart = unquote(String(rest[inRange.upperBound...]).trimmingCharacters(in: .whitespaces))
                if !urlPart.isEmpty && !appPart.isEmpty {
                    return .openURLInApp(url: urlPart, app: appPart)
                }
            }
            return .openURL(unquote(rest))
        case "done", "finish":
            return .done(summary: unquote(rest).replacingOccurrences(of: "\\n", with: "\n"))
        case "stop", "hangup":
            return .stop(reason: rest.isEmpty ? nil : unquote(rest).replacingOccurrences(of: "\\n", with: "\n"))
        default:
            return nil
        }
    }

    // MARK: - Sub-Parsers

    private func pointerTokens(_ rest: String) -> [String] {
        rest.replacingOccurrences(of: #",\s+"#, with: ",", options: .regularExpression)
            .split(whereSeparator: \.isWhitespace).map(String.init)
    }

    private func parseMove(_ rest: String) -> DesktopAction? {
        let tokens = pointerTokens(rest)
        guard let token = tokens.first, tokens.count <= 2, let point = parsePoint(token) else { return nil }
        let coords = Self.stripPointWrappers(token).split(separator: ",")
        let relative = coords.contains { $0.hasPrefix("+") || $0.hasPrefix("-") }
        let speed = tokens.count > 1 ? Double(tokens[1]) : nil
        guard tokens.count == 1 || speed?.isFinite == true else { return nil }
        return .move(x: point.x, y: point.y, relative: relative, speed: speed)
    }

    private func parseClickText(_ rest: String, defaultCount: Int) -> DesktopAction? {
        var remaining = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !remaining.isEmpty else { return nil }
        var button: MouseButton = .left
        var count = defaultCount
        var near: CGPoint?

        // Optional leading modifiers before the text label (e.g. `double`, `right`)
        while true {
            let parts = remaining.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
            guard let head = parts.first else { break }
            let lower = head.lowercased()
            if let b = MouseButton(rawValue: lower), parts.count > 1 {
                button = b
                remaining = String(parts[1]).trimmingCharacters(in: .whitespaces)
            } else if (lower == "double" || lower == "2"), parts.count > 1 {
                count = 2
                remaining = String(parts[1]).trimmingCharacters(in: .whitespaces)
            } else if (lower == "triple" || lower == "3"), parts.count > 1 {
                count = 3
                remaining = String(parts[1]).trimmingCharacters(in: .whitespaces)
            } else {
                break
            }
        }

        // Optional trailing `near X,Y` (or `@(X,Y)`)
        if let nearRange = remaining.range(of: " near ", options: [.backwards, .caseInsensitive]) {
            let coordStr = String(remaining[nearRange.upperBound...]).trimmingCharacters(in: .whitespaces)
            if let pt = parsePoint(coordStr.replacingOccurrences(of: #",\s+"#, with: ",", options: .regularExpression)) {
                near = pt
                remaining = String(remaining[..<nearRange.lowerBound]).trimmingCharacters(in: .whitespaces)
            }
        }

        let query = unquote(remaining).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }
        return .clickText(query: query, button: button, count: count, near: near)
    }

    private func parseClick(_ rest: String, defaultCount: Int) -> DesktopAction {
        var button: MouseButton?
        var count: Int?
        var point: CGPoint?
        for token in pointerTokens(rest) {
            let lower = token.lowercased()
            if let parsed = MouseButton(rawValue: lower), button == nil {
                button = parsed
            } else if ["double", "triple", "2", "3"].contains(lower), count == nil {
                count = ["double", "2"].contains(lower) ? 2 : 3
            } else if let parsed = parsePoint(token), point == nil {
                point = parsed
            } else {
                // A missing coordinate is legal. A malformed one must never click the cursor.
                return .local(.invalid)
            }
        }
        return .click(button: button ?? .left, count: count ?? defaultCount, point: point)
    }

    private func parseDrag(_ rest: String) -> DesktopAction? {
        var points: [CGPoint] = []
        var button: MouseButton?
        var speed: Double?
        for token in pointerTokens(rest) {
            if let point = parsePoint(token), points.count < 2 { points.append(point) }
            else if let b = MouseButton(rawValue: token.lowercased()), button == nil { button = b }
            else if let value = Double(token), value.isFinite, speed == nil { speed = value }
            else { return nil }
        }
        guard let end = points.last else { return nil }
        return .drag(from: points.count == 2 ? points.first : nil, to: end, button: button ?? .left, speed: speed)
    }

    private func parseScroll(_ rest: String) -> DesktopAction? {
        let tokens = pointerTokens(rest)
        guard let first = tokens.first, tokens.count <= 2 else { return nil }
        let parts = first.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count <= 2, let dy = Int32(parts[0]),
              let dx = parts.count == 2 ? Int32(parts[1]) : 0 else { return nil }
        let point = tokens.count == 2 ? parsePoint(tokens[1]) : nil
        guard tokens.count == 1 || point != nil else { return nil }
        return .scroll(dy: Int(dy), dx: Int(dx), point: point)
    }

    private func parsePress(_ rest: String) -> DesktopAction? {
        guard !rest.isEmpty else { return nil }
        let normalized = rest.replacingOccurrences(of: " ", with: "+")
        let keys = normalized
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
            .filter { !$0.isEmpty }
        guard !keys.isEmpty else { return nil }
        return .press(keys: keys)
    }

    private func parseHold(_ rest: String) -> DesktopAction? {
        let lower = rest.lowercased()
        if let btn = MouseButton(rawValue: lower) {
            return .holdMouse(button: btn)
        }
        guard !lower.isEmpty else { return nil }
        return .holdKey(key: lower)
    }

    private func parseConfirm(_ rest: String) -> DesktopAction? {
        if rest.lowercased() == "cancel" {
            return .cancelConfirmation
        }
        let tokens = rest.split(maxSplits: 2, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace }).map(String.init)
        guard tokens.count >= 2,
              let ms = Int(tokens[0]),
              let pt = parsePoint(tokens[1])
        else { return nil }
        let reason = tokens.count > 2 ? unquote(tokens[2]) : "Review action"
        return .confirm(milliseconds: max(500, ms), point: pt, reason: reason)
    }

    private func parseDrawing(kind: String, rest: String, fallbackInkID: String? = nil) -> DesktopAction? {
        guard let drawKind = DrawingSpec.Kind(rawValue: kind) else { return nil }

        // card X,Y [width W] [color #RRGGBB] [id=NAME] [group=NAME] : TITLE | BODY (or just BODY)
        if drawKind == .card {
            let colonSplit = rest.split(separator: ":", maxSplits: 1)
            guard colonSplit.count == 2 else { return nil }
            let headerTokens = colonSplit[0].split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard let first = headerTokens.first, let pt = parsePoint(first) else { return nil }
            var colorHex = "#3B82F6"
            var cardWidth: CGFloat = 320
            var id = ""
            var groupID: String?
            var i = 1
            while i < headerTokens.count {
                let tok = headerTokens[i]
                let lower = tok.lowercased()
                if tok.hasPrefix("#") {
                    colorHex = tok
                } else if let named = namedColorHex(lower) {
                    colorHex = named
                } else if lower == "width", i + 1 < headerTokens.count, let w = Double(headerTokens[i + 1]) {
                    cardWidth = CGFloat(max(160, min(720, w)))
                    i += 1
                } else if tok.hasPrefix("id=") {
                    id = String(tok.dropFirst(3))
                } else if tok.hasPrefix("group=") {
                    groupID = String(tok.dropFirst(6))
                } else if tok.hasPrefix("canvas=") {
                    groupID = String(tok.dropFirst(7))
                }
                i += 1
            }
            let bodyRaw = String(colonSplit[1]).trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\n", with: "\n")
            let parts = bodyRaw.split(separator: "|", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
            let title = parts.count == 2 ? parts[0] : nil
            let body = parts.count == 2 ? parts[1] : bodyRaw
            return .draw(DrawingSpec(id: id, groupID: groupID, kind: .card, points: [pt], colorHex: colorHex, width: cardWidth, title: title, text: body))
        }

        if drawKind == .label {
            // label X,Y [COLOR] [style STYLE] [emphasized] [id=NAME] [group=NAME] : TEXT
            let colonSplit = rest.split(separator: ":", maxSplits: 1)
            guard colonSplit.count == 2 else { return nil }
            let headerTokens = colonSplit[0].split(whereSeparator: { $0.isWhitespace }).map(String.init)
            guard let first = headerTokens.first, let pt = parsePoint(first) else { return nil }
            var colorHex = "#FFFFFF"
            var style: DrawingTextStyle = .headline
            var emphasized = false
            var id = ""
            var groupID: String?
            var i = 1
            while i < headerTokens.count {
                let tok = headerTokens[i]
                let lower = tok.lowercased()
                if tok.hasPrefix("#") {
                    colorHex = tok
                } else if let named = namedColorHex(lower) {
                    colorHex = named
                } else if lower == "style", i + 1 < headerTokens.count {
                    style = DrawingTextStyle(rawValue: headerTokens[i + 1].lowercased()) ?? .headline
                    i += 1
                } else if lower == "emphasized" {
                    emphasized = true
                } else if tok.hasPrefix("id=") {
                    id = String(tok.dropFirst(3))
                } else if tok.hasPrefix("group=") {
                    groupID = String(tok.dropFirst(6))
                } else if tok.hasPrefix("canvas=") {
                    groupID = String(tok.dropFirst(7))
                }
                i += 1
            }
            let text = String(colonSplit[1]).trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\n", with: "\n")
            return .draw(DrawingSpec(id: id, groupID: groupID, kind: .label, points: [pt], colorHex: colorHex, text: text, textStyle: style, emphasized: emphasized))
        }

        // ink [pen|highlighter|eraser] [#RRGGBB] [size N] [id=NAME] [group=NAME] X1,Y1 X2,Y2 ...
        if drawKind == .ink {
            let tokens = rest.split(whereSeparator: { $0.isWhitespace }).map(String.init)
            var tool: DrawingSpec.InkTool = .pen
            var colorHex = "#FF3B30"
            var width: CGFloat = 5.0
            var id = ""
            var groupID: String?
            var pts: [CGPoint] = []
            var i = 0
            while i < tokens.count {
                let tok = tokens[i]
                let lower = tok.lowercased()
                if let pt = parsePoint(tok) {
                    pts.append(pt)
                } else if lower == "pen" || lower.hasPrefix("pen") {
                    tool = .pen
                } else if lower == "highlighter" || lower == "bg" || lower == "marker" {
                    tool = .highlighter
                    if width == 5.0 { width = 18.0 }
                } else if lower == "eraser" || lower == "erase" {
                    tool = .eraser
                } else if tok.hasPrefix("#") {
                    colorHex = tok
                } else if let named = namedColorHex(lower) {
                    colorHex = named
                } else if (lower == "size" || lower == "width"), i + 1 < tokens.count, let w = Double(tokens[i + 1]) {
                    width = CGFloat(max(1, min(80, w)))
                    i += 1
                } else if tok.hasPrefix("id=") {
                    id = String(tok.dropFirst(3))
                } else if tok.hasPrefix("group=") {
                    groupID = String(tok.dropFirst(6))
                } else if tok.hasPrefix("canvas=") {
                    groupID = String(tok.dropFirst(7))
                }
                i += 1
            }
            guard pts.count >= 2 else { return nil }
            let finalID = id.isEmpty ? (fallbackInkID ?? "") : id
            return .draw(DrawingSpec(id: finalID, groupID: groupID, kind: .ink, points: pts, colorHex: colorHex, width: width, inkTool: tool))
        }

        let tokens = rest.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let geom = tokens.first else { return nil }
        var colorHex = "#3B82F6"
        var fillHex: String?
        var strokeHex: String?
        var width: CGFloat = 3.5
        var cornerRadius: CGFloat = 12
        var id = ""
        var groupID: String?

        var i = 1
        while i < tokens.count {
            let tok = tokens[i]
            let lower = tok.lowercased()
            if tok.hasPrefix("#") {
                colorHex = tok
            } else if let named = namedColorHex(lower) {
                colorHex = named
            } else if (lower == "fill" || lower == "tint"), i + 1 < tokens.count {
                fillHex = namedColorHex(tokens[i + 1].lowercased()) ?? tokens[i + 1]
                i += 1
            } else if lower == "stroke", i + 1 < tokens.count {
                strokeHex = namedColorHex(tokens[i + 1].lowercased()) ?? tokens[i + 1]
                i += 1
            } else if lower == "width", i + 1 < tokens.count, let w = Double(tokens[i + 1]) {
                width = CGFloat(w)
                i += 1
            } else if lower == "radius", i + 1 < tokens.count, let r = Double(tokens[i + 1]) {
                cornerRadius = CGFloat(max(0, r))
                i += 1
            } else if tok.hasPrefix("id=") {
                id = String(tok.dropFirst(3))
            } else if tok.hasPrefix("group=") {
                groupID = String(tok.dropFirst(6))
            } else if tok.hasPrefix("canvas=") {
                groupID = String(tok.dropFirst(7))
            }
            i += 1
        }

        if drawKind == .circle {
            let nums = geom.split(separator: ",").compactMap { Double($0) }
            guard nums.count == 3 else { return nil }
            return .draw(DrawingSpec(
                id: id,
                groupID: groupID,
                kind: .circle,
                points: [CGPoint(x: nums[0], y: nums[1])],
                radius: CGFloat(nums[2]),
                colorHex: colorHex,
                fillHex: fillHex,
                strokeHex: strokeHex,
                width: width
            ))
        }

        if drawKind == .arc {
            let nums = geom.split(separator: ",").compactMap { Double($0) }
            guard nums.count == 5 else { return nil }
            return .draw(DrawingSpec(
                id: id,
                groupID: groupID,
                kind: .arc,
                points: [CGPoint(x: nums[0], y: nums[1])],
                radius: CGFloat(nums[2]),
                startAngle: CGFloat(nums[3]),
                endAngle: CGFloat(nums[4]),
                colorHex: colorHex,
                strokeHex: strokeHex,
                width: width
            ))
        }

        if drawKind == .polyline {
            let pts = tokens.compactMap { parsePoint($0) }
            guard pts.count >= 2 else { return nil }
            return .draw(DrawingSpec(id: id, groupID: groupID, kind: .polyline, points: pts, colorHex: colorHex, strokeHex: strokeHex, width: width))
        }

        // box / rect / fill / line / arrow / platter: X1,Y1,X2,Y2
        let nums = geom.split(separator: ",").compactMap { Double($0) }
        guard nums.count == 4 else { return nil }
        return .draw(DrawingSpec(
            id: id,
            groupID: groupID,
            kind: drawKind,
            points: [CGPoint(x: nums[0], y: nums[1]), CGPoint(x: nums[2], y: nums[3])],
            cornerRadius: cornerRadius,
            colorHex: colorHex,
            fillHex: fillHex,
            strokeHex: strokeHex,
            width: width
        ))
    }

    private func namedColorHex(_ name: String) -> String? {
        switch name {
        case "red": return "#FF3B30"
        case "orange": return "#FF9500"
        case "yellow": return "#FFCC00"
        case "green": return "#34C759"
        case "mint": return "#00C7BE"
        case "teal": return "#30B0C7"
        case "cyan": return "#32ADE6"
        case "blue": return "#007AFF"
        case "indigo": return "#5856D6"
        case "purple": return "#AF52DE"
        case "pink": return "#FF2D55"
        case "white": return "#FFFFFF"
        case "black": return "#000000"
        case "gray", "grey": return "#8E8E93"
        default: return nil
        }
    }

    /// edit_drawing ID_OR_GROUP [move +DX,-DY | to X,Y] [#COLOR|red|...] [fill #COLOR] [width N] [radius N] [group=NAME] [: TITLE | BODY]
    private func parseEditDrawing(_ rest: String) -> DesktopAction? {
        let colonSplit = rest.split(separator: ":", maxSplits: 1)
        let header = String(colonSplit[0]).trimmingCharacters(in: .whitespaces)
        let tokens = header.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let targetID = tokens.first, !targetID.isEmpty else { return nil }

        var delta: CGVector?
        var moveTo: CGPoint?
        var colorHex: String?
        var fillHex: String?
        var width: CGFloat?
        var radius: CGFloat?
        var groupID: String?

        var i = 1
        while i < tokens.count {
            let tok = tokens[i]
            let lower = tok.lowercased()
            if lower == "move", i + 1 < tokens.count, let pt = parsePoint(tokens[i + 1]) {
                delta = CGVector(dx: pt.x, dy: pt.y)
                i += 1
            } else if lower == "to", i + 1 < tokens.count, let pt = parsePoint(tokens[i + 1]) {
                moveTo = pt
                i += 1
            } else if tok.hasPrefix("#") {
                colorHex = tok
            } else if let named = namedColorHex(lower) {
                colorHex = named
            } else if (lower == "fill" || lower == "tint"), i + 1 < tokens.count {
                fillHex = namedColorHex(tokens[i + 1].lowercased()) ?? tokens[i + 1]
                i += 1
            } else if (lower == "width" || lower == "size"), i + 1 < tokens.count, let w = Double(tokens[i + 1]) {
                width = CGFloat(w)
                i += 1
            } else if lower == "radius", i + 1 < tokens.count, let r = Double(tokens[i + 1]) {
                radius = CGFloat(r)
                i += 1
            } else if tok.hasPrefix("group=") {
                groupID = String(tok.dropFirst(6))
            } else if tok.hasPrefix("canvas=") {
                groupID = String(tok.dropFirst(7))
            }
            i += 1
        }

        var title: String?
        var text: String?
        if colonSplit.count == 2 {
            let bodyRaw = String(colonSplit[1]).trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\n", with: "\n")
            let parts = bodyRaw.split(separator: "|", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
            if parts.count == 2 {
                title = parts[0]
                text = parts[1]
            } else {
                text = bodyRaw
            }
        }

        return .editDrawing(DrawingEdit(
            targetID: targetID,
            delta: delta,
            moveTo: moveTo,
            colorHex: colorHex,
            fillHex: fillHex,
            width: width,
            radius: radius,
            title: title,
            text: text,
            groupID: groupID
        ))
    }

    /// expand_drawing ID [X,Y X2,Y2 ...] [X1,Y1,X2,Y2] [radius +N|N] [: APPENDED_TEXT]
    private func parseExpandDrawing(_ rest: String) -> DesktopAction? {
        let colonSplit = rest.split(separator: ":", maxSplits: 1)
        let header = String(colonSplit[0]).trimmingCharacters(in: .whitespaces)
        let tokens = header.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let targetID = tokens.first, !targetID.isEmpty else { return nil }

        var appendPoints: [CGPoint] = []
        var boundsPoints: [CGPoint] = []
        var deltaRadius: CGFloat?
        var newRadius: CGFloat?

        var i = 1
        while i < tokens.count {
            let tok = tokens[i]
            let lower = tok.lowercased()
            if lower == "radius", i + 1 < tokens.count {
                let raw = tokens[i + 1]
                if raw.hasPrefix("+") || raw.hasPrefix("-"), let d = Double(raw) {
                    deltaRadius = CGFloat(d)
                } else if let r = Double(raw) {
                    newRadius = CGFloat(r)
                }
                i += 1
            } else if let pt = parsePoint(tok) {
                appendPoints.append(pt)
            } else {
                let nums = tok.split(separator: ",").compactMap { Double($0) }
                if nums.count == 4 {
                    boundsPoints = [CGPoint(x: nums[0], y: nums[1]), CGPoint(x: nums[2], y: nums[3])]
                }
            }
            i += 1
        }

        let appendText: String? = colonSplit.count == 2
            ? String(colonSplit[1]).trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "\\n", with: "\n")
            : nil

        return .expandDrawing(DrawingExpand(
            targetID: targetID,
            appendPoints: appendPoints,
            appendText: appendText,
            deltaRadius: deltaRadius,
            newRadius: newRadius,
            boundsPoints: boundsPoints
        ))
    }

    private func parseVFSRead(_ rest: String) -> DesktopAction? {
        let tokens = rest.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard let path = tokens.first, !path.isEmpty else { return nil }
        var offset: Int?
        var limit: Int?
        var i = 1
        while i < tokens.count {
            let lower = tokens[i].lowercased()
            if lower == "offset", i + 1 < tokens.count, let v = Int(tokens[i + 1]) {
                offset = v
                i += 1
            } else if lower == "limit", i + 1 < tokens.count, let v = Int(tokens[i + 1]) {
                limit = v
                i += 1
            }
            i += 1
        }
        return .vfs(.read(path: unquote(path), offset: offset, limit: limit))
    }

    private func parseVFSWrite(_ rest: String, append: Bool) -> DesktopAction? {
        let parts = rest.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
        guard parts.count == 2 else { return nil }
        let path = String(parts[0])
        let content = unquote(String(parts[1])).replacingOccurrences(of: "\\n", with: "\n")
        return .vfs(append ? .append(path: path, content: content) : .write(path: path, content: content))
    }

    /// vfs_patch PATH OLD_TEXT => NEW_TEXT
    private func parseVFSPatch(_ rest: String) -> DesktopAction? {
        let parts = rest.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
        guard parts.count == 2 else { return nil }
        let path = unquote(String(parts[0]))
        let body = String(parts[1])
        guard let range = body.range(of: "=>") else { return nil }
        let find = unquote(String(body[..<range.lowerBound]).trimmingCharacters(in: .whitespaces)).replacingOccurrences(of: "\\n", with: "\n")
        let replace = unquote(String(body[range.upperBound...]).trimmingCharacters(in: .whitespaces)).replacingOccurrences(of: "\\n", with: "\n")
        guard !find.isEmpty else { return nil }
        return .vfs(.patch(path: path, find: find, replace: replace))
    }

    /// memorize [preferences|memory|apps/NAME] FACT
    private func parseMemorize(_ rest: String) -> DesktopAction? {
        let trimmed = rest.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(maxSplits: 1, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
        if parts.count == 2 {
            let head = String(parts[0]).lowercased()
            if head == "preferences" || head == "preferences.md" || head == "memory" || head == "memory.md" || head.hasPrefix("apps/") {
                let fact = unquote(String(parts[1])).replacingOccurrences(of: "\\n", with: "\n")
                return .vfs(.memorize(fact: fact, category: head))
            }
        }
        return .vfs(.memorize(fact: unquote(trimmed).replacingOccurrences(of: "\\n", with: "\n"), category: nil))
    }

    /// Translates DeepSeek `<｜DSML｜ invoke ... />`, `<｜DSML｜ invoke name="X">ARG</｜DSML｜ parameter>`,
    /// and even malformed unclosed-quote variants like `<｜DSML｜ invoke name="scroll -600 940,600</｜DSML｜ parameter>`
    /// into native DesktopActions so DeepSeek models execute every command seamlessly!
    private func parseDSMLOrXMLTag(_ line: String) -> DesktopAction? {
        let normalized = line
            .replacingOccurrences(of: "\u{FF5C}", with: "|")
            .replacingOccurrences(of: "\u{200B}", with: "")
            .replacingOccurrences(of: "\u{200C}", with: "")
            .replacingOccurrences(of: "\u{200D}", with: "")
            .replacingOccurrences(of: "\u{FEFF}", with: "")
        let lower = normalized.lowercased()

        // Ignore container open/close tags like `<|DSML| calls>`, `</|DSML| calls>`, `</ calls>`
        if lower.contains("calls>") || lower.contains("function_calls>") {
            return nil
        }

        // Standalone closing invoke tag on its own line -> flush any buffered multi-line DSML invoke
        if lower.hasPrefix("</") || lower.hasPrefix("< /") {
            if lower.contains("invoke") {
                defer {
                    pendingDSMLInvokeName = nil
                    pendingDSMLParams.removeAll()
                }
                if let name = pendingDSMLInvokeName {
                    return buildActionFromDSML(name: name, params: pendingDSMLParams)
                }
            }
            return nil
        }

        // Handle malformed unclosed-quote DeepSeek invoke lines like:
        //   `<|DSML| invoke name="scroll -600 940,600</|DSML| parameter>`
        //   `< invoke name="click 940,650/></ invoke>`
        //   `<|DSML| invoke name="open_app Safari</|DSML| parameter>`
        if lower.contains("invoke"), let nameRange = lower.range(of: "name=\"") {
            let afterNameStart = normalized.index(normalized.startIndex, offsetBy: lower.distance(from: lower.startIndex, to: nameRange.upperBound))
            let tail = String(normalized[afterNameStart...])
            let firstQuote = tail.firstIndex(of: "\"")
            let firstAngle = tail.firstIndex(of: "<")
            let isUnclosedNameWithCommand = (firstAngle != nil && (firstQuote == nil || firstAngle! < firstQuote!))
            if isUnclosedNameWithCommand, let cut = firstAngle {
                let rawCmd = String(tail[..<cut])
                    .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "\"/")))
                if !rawCmd.isEmpty, let parsed = parseCompletedLine(rawCmd) {
                    pendingDSMLInvokeName = nil
                    pendingDSMLParams.removeAll()
                    return parsed
                }
            }
        }

        let attrs = extractXMLAttributes(from: normalized)
        let inner = extractXMLInnerText(from: normalized)
        let isSelfClosing = normalized.hasSuffix("/>")

        if lower.contains("invoke") {
            guard let name = attrs["name"]?.lowercased() else { return nil }
            var merged = attrs
            if let inner, !inner.isEmpty {
                merged["value"] = inner
            }
            // If self-closing OR already has a closing tag on the same line (e.g. `</|DSML| parameter>` or `</ invoke>`),
            // execute immediately and clear pending state so the next `</ invoke>` line won't double-fire!
            if isSelfClosing || lower.contains("</") || lower.contains("< /") {
                pendingDSMLInvokeName = nil
                pendingDSMLParams.removeAll()
                return buildActionFromDSML(name: name, params: merged)
            }
            pendingDSMLInvokeName = name
            pendingDSMLParams = merged
            return nil
        }

        if lower.contains("parameter") {
            guard let paramName = attrs["name"]?.lowercased() else { return nil }
            if isSelfClosing, pendingDSMLInvokeName == nil {
                return buildActionFromDSML(name: paramName, params: attrs)
            }
            if let val = inner ?? attrs["value"] {
                pendingDSMLParams[paramName] = val
            } else {
                for (k, v) in attrs where k != "name" {
                    pendingDSMLParams[k] = v
                }
            }
            return nil
        }

        return nil
    }

    private func extractXMLAttributes(from s: String) -> [String: String] {
        var out: [String: String] = [:]
        let header: String
        if let gt = s.firstIndex(of: ">") {
            header = String(s[..<gt])
        } else {
            header = s
        }
        let pattern = #"([A-Za-z0-9_\-]+)\s*=\s*(?:"([^"]*)"|'([^']*)')"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return out }
        let ns = header as NSString
        for m in regex.matches(in: header, range: NSRange(location: 0, length: ns.length)) {
            let key = ns.substring(with: m.range(at: 1)).lowercased()
            let valRange = m.range(at: 2).location != NSNotFound ? m.range(at: 2) : m.range(at: 3)
            if valRange.location != NSNotFound {
                out[key] = ns.substring(with: valRange)
            }
        }
        return out
    }

    private func extractXMLInnerText(from s: String) -> String? {
        guard let gt = s.firstIndex(of: ">") else { return nil }
        let after = s[s.index(after: gt)...]
        // Look for closing tag `</` or `< /` from the END (so shell redirections like `2>/dev/null` don't truncate!)
        let closeRange = after.range(of: "</", options: .backwards) ?? after.range(of: "< /", options: .backwards)
        guard let closeRange else { return nil }
        var inner = String(after[..<closeRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        // Strip stray trailing `</` or `/>` artifacts (e.g. `https://...<​/</|DSML| parameter>`)
        while inner.hasSuffix("/>") || inner.hasSuffix("</") || inner.hasSuffix("<") {
            if inner.hasSuffix("/>") || inner.hasSuffix("</") {
                inner.removeLast(2)
            } else {
                inner.removeLast()
            }
            inner = inner.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return inner.isEmpty ? nil : inner
    }

    private func buildActionFromDSML(name: String, params: [String: String]) -> DesktopAction? {
        // 1. If there is a positional inline value (DeepSeek's most common form:
        //    `<|DSML| invoke name="click" string="false">945,438</|DSML| parameter>`),
        //    delegate straight to our full line grammar parser so EVERY verb works identically!
        if let val = params["value"], !val.isEmpty {
            let reconstructed = "\(name) \(val)"
            if let parsed = parseCompletedLine(reconstructed) {
                return parsed
            }
        }

        // 2. Otherwise handle named attribute form (`name="open_url" url="..."`, `name="click" x="100" y="200"`, etc.)
        switch name {
        case "open_url", "openurl":
            if let url = params["url"] ?? params["href"], !url.isEmpty {
                return .openURL(url)
            }
        case "open_app", "openapp", "launch":
            if let app = params["app"] ?? params["app_name"] ?? params["target"], !app.isEmpty {
                return .openApp(app)
            }
        case "wait", "sleep":
            let msStr = params["ms"] ?? params["milliseconds"] ?? params["duration"] ?? "300"
            let ms = Int(msStr) ?? 300
            return name == "sleep" ? .sleep(milliseconds: max(0, ms)) : .wait(milliseconds: max(0, ms))
        case "move":
            if let x = params["x"].flatMap(Double.init), let y = params["y"].flatMap(Double.init) {
                return .move(x: x, y: y, relative: false, speed: params["speed"].flatMap(Double.init))
            }
        case "click":
            let btn = params["button"].flatMap { MouseButton(rawValue: $0.lowercased()) } ?? .left
            let count = params["count"].flatMap(Int.init) ?? 1
            let pt: CGPoint? = {
                if let x = params["x"].flatMap(Double.init), let y = params["y"].flatMap(Double.init) {
                    return CGPoint(x: x, y: y)
                }
                return nil
            }()
            return .click(button: btn, count: count, point: pt)
        case "scroll":
            let dy = params["dy"].flatMap(Int.init) ?? -300
            let dx = params["dx"].flatMap(Int.init) ?? 0
            let pt: CGPoint? = {
                if let x = params["x"].flatMap(Double.init), let y = params["y"].flatMap(Double.init) {
                    return CGPoint(x: x, y: y)
                }
                return nil
            }()
            return .scroll(dy: dy, dx: dx, point: pt)
        case "text", "type":
            if let t = params["text"] ?? params["content"] {
                return .text(t)
            }
        case "press", "key":
            if let k = params["keys"] ?? params["key"] {
                return parsePress(k)
            }
        case "hotkey":
            if let hk = params["hotkey"].flatMap({ SymbolicHotKey(rawValue: $0.lowercased()) }) {
                return .hotkey(hk)
            }
        case "inspect":
            return .inspect
        case "research", "research_then":
            if let query = params["query"] { return parseCompletedLine(name + " " + query) }
        case "status":
            if let msg = params["message"] ?? params["text"] {
                return .status(msg)
            }
        case "done", "finish":
            let summary = (params["summary"] ?? params["answer"] ?? params["message"] ?? params["text"] ?? "")
                .replacingOccurrences(of: "\\n", with: "\n")
            return .done(summary: summary)
        case "clear_annotations", "clear":
            return .clearAnnotations
        default:
            break
        }
        return nil
    }

    private static func stripPointWrappers(_ token: String) -> String {
        var s = token
        if s.hasPrefix("@") { s.removeFirst() }
        if s.hasPrefix("("), s.hasSuffix(")"), s.count >= 3 {
            s.removeFirst()
            s.removeLast()
        }
        return s
    }

    /// Strips a single outer pair of double quotes when models accidentally write `text "KI 2026"`.
    /// Preserves strings with internal quotes like `text "a" and "b"` or `text He said "hi"`.
    private static func unwrapSimpleQuotes(_ raw: String) -> String {
        guard raw.count >= 2, raw.hasPrefix("\""), raw.hasSuffix("\"") else { return raw }
        let inner = String(raw.dropFirst().dropLast())
        guard !inner.contains("\"") else { return raw }
        return inner
    }

    private func parsePoint(_ token: String) -> CGPoint? {
        let cleaned = Self.stripPointWrappers(token)
        let parts = cleaned.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let x = Double(parts[0]),
              let y = Double(parts[1]), abs(x) <= 100_000, abs(y) <= 100_000
        else { return nil }
        return CGPoint(x: x, y: y)
    }

    private func unquote(_ s: String) -> String {
        if s.count >= 2, (s.hasPrefix("\"") && s.hasSuffix("\"")) || (s.hasPrefix("'") && s.hasSuffix("'")) {
            return String(s.dropFirst().dropLast())
        }
        return s
    }
}
