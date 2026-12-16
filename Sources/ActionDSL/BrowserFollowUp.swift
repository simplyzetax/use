import Foundation

/// A change of search channel is not a request to infer a new subject from
/// the desktop. Keep one user-authored topic, never answers or recalled notes.
public struct BrowserFollowUp: Sendable, Equatable {
    public let subject: String
    public let url: URL
    public let query: String

    public enum Resolution: Equatable {
        case independent, clarify, search(BrowserFollowUp)
    }

    public static func resolve(_ text: String, previous: String?, age: TimeInterval) -> Resolution {
        let options: String.CompareOptions = [.caseInsensitive, .regularExpression]
        let words = text.lowercased().split { !$0.isLetter && !$0.isNumber }.map(String.init)
        let vocabulary = Set("ok okay ja gut halt eben los na dann doch bitte mal jetzt lieber einfach stattdessen nochmal noch einmal direkt weiter schau schaue nach such suche google recherchier recherchiere das es danach dafür dazu im in mit dem den über browser internet web netz mach mache versuch versuche probier probiere verwende nutze nutz öffne kannst du auch online then please just now instead again look check search try it this that up for on the with your use using a my can you do via".split(separator:" ").map(String.init))
        guard words.contains(where: { ["browser","internet","web","netz","online","google"].contains($0) }),
              words.allSatisfy(vocabulary.contains) else { return .independent }
        guard words.contains(where: { !["browser","internet","web","netz","online","google","öffne","open","den","the","bitte","please"].contains($0) }) else { return .independent }
        guard let subject = previous?.trimmingCharacters(in:.whitespacesAndNewlines),
              (0...300).contains(age), (5...300).contains(subject.count),
              !subject.contains(where: \.isNewline), !subject.contains("@"), !subject.contains("://"),
              subject.range(of: #"\b(nicht|kein\w*|ohne|never|not|offline|lokal\w*|privat\w*|vertraulich\w*|confidential|internal|intern\w*|password|passwort|api[ -]?key|token|secret|slack|mail|clipboard|nachricht\w*|dokument\w*|datei\w*|inbox|kund\w*|mandant\w*|mein\w*|unsere\w*|my|our|this|that|hier|dazu|darüber|davon|bildschirm|screen)\b"#,options:options) == nil,
              subject.contains("?") || subject.range(of: #"\b(such\w*|find\w*|schau\w*|recherch\w*|vergleich\w*|welche\w*|gibt es|was ist|wie|wer|wo|search|compare|what|who|where|how|look up)\b"#, options:options) != nil
        else { return .clarify }
        let query = subject.trimmingCharacters(in: CharacterSet(charactersIn: "?.! "))
        let filler = Set("was ist das es gibt sind wie wo wer welche mit gut bitte schau mal suche nach such what is are look up find how who where please you can do the".split(separator:" ").map(String.init))
        guard query.lowercased().split(whereSeparator: { !$0.isLetter && !$0.isNumber })
            .contains(where: { $0.count >= 3 && !filler.contains(String($0)) && !vocabulary.contains(String($0)) }) else { return .clarify }
        var components = URLComponents(string: "https://www.google.com/search")!
        components.queryItems = [URLQueryItem(name:"q", value:query)]
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of:"+",with:"%2B")
        guard let url = components.url else { return .clarify }
        return .search(Self(subject: subject, url: url, query: query))
    }

    public func permits(_ action: DesktopAction, launching: Bool) -> Bool {
        if launching { return action == .openURL(url.absoluteString) }
        switch action {
        case .status, .done, .stop, .inspect, .wait, .local(.waitFor), .scroll: return true
        default: return false
        }
    }

    public func matches(title: String?, values: [String]) -> Bool {
        if title?.localizedCaseInsensitiveContains(query) == true { return true }
        return values.contains { value in
            if value.caseInsensitiveCompare(query) == .orderedSame { return true }
            guard let page = URLComponents(string: value.replacingOccurrences(of:"+",with:" ")),
                  page.host == url.host, page.path == url.path else { return false }
            return page.queryItems?.contains(URLQueryItem(name:"q",value:query)) == true
        }
    }
}
