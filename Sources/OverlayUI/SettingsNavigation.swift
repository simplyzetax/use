import SwiftUI

enum SettingsPage: String, CaseIterable {
    case general = "General", models = "Models", voice = "Voice", permissions = "Permissions"
    case instructions = "Instructions", memory = "Memory", sessions = "Sessions", review = "Harness Review"

    var icon: (String, Color) {
        switch self {
        case .general: ("gearshape.fill", .gray)
        case .models: ("cpu", .indigo)
        case .voice: ("waveform", .pink)
        case .permissions: ("hand.raised.fill", .blue)
        case .instructions: ("text.alignleft", .orange)
        case .memory: ("brain.head.profile", .purple)
        case .sessions: ("clock.arrow.circlepath", .teal)
        case .review: ("stethoscope", .green)
        }
    }

    var keywords: String {
        switch self {
        case .general: "speed tier fastest balanced careful timing HUD latency cache keyboard shortcuts"
        case .models: "provider api key model routing codex chatgpt claude anthropic cerebras openrouter endpoint custom recovery clef reasoning planning lookahead protocol desktop"
        case .voice: "speech language transcription offline apple openrouter microphone deutsch english"
        case .permissions: "accessibility screen recording mouse keyboard privacy access"
        case .instructions: "custom instructions prompt rules"
        case .memory: "learning auto learn preferences workflows history reset notes"
        case .sessions: "debug traces steps export folder history screenshots"
        case .review: "codex claude feedback example harness analysis"
        }
    }

    static func results(_ query: String) -> [Self] {
        let terms = query.split(whereSeparator: \.isWhitespace)
        return allCases.filter { page in
            terms.allSatisfy { (page.rawValue + " " + page.keywords).localizedCaseInsensitiveContains($0) }
        }
    }
}

struct SettingsNavigation {
    var page: SettingsPage
    private(set) var back: [SettingsPage] = []
    private(set) var forward: [SettingsPage] = []

    mutating func select(_ newPage: SettingsPage) {
        guard newPage != page else { return }
        back.append(page)
        page = newPage
        forward.removeAll()
    }

    mutating func previous() {
        guard let destination = back.popLast() else { return }
        forward.append(page)
        page = destination
    }

    mutating func next() {
        guard let destination = forward.popLast() else { return }
        back.append(page)
        page = destination
    }
}

struct SettingsSidebar: View {
    @Binding var navigation: SettingsNavigation
    @State private var query = ""
    @FocusState private var searching: Bool
    @State private var hover: SettingsPage?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 55)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass")
                TextField("Search Settings", text: $query)
                    .textFieldStyle(.plain)
                    .focused($searching)
                    .onSubmit { if let first = SettingsPage.results(query).first { select(first) } }
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).accessibilityLabel("Clear search")
                }
            }
            .foregroundStyle(Color.mutedInk)
            .padding(.horizontal, 10).frame(height: 29)
            .background(Color.softFill.opacity(0.73), in: Capsule())
            .overlay(Capsule().strokeBorder(searching ? Color.ember : .clear, lineWidth: 1.5))
            .background(Button("Find") { searching = true }.keyboardShortcut("f").hidden())
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 9) {
                        UseBadge()
                        RowCaption("Use", "Version " + (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"))
                            .fontWeight(.semibold)
                    }
                    .padding(.horizontal, 9).padding(.vertical, 16)
                    let matches = SettingsPage.results(query)
                    if matches.isEmpty { Text("No matching settings").foregroundStyle(Color.mutedInk).padding(8) }
                    ForEach(matches, id: \.self) { page in
                        let selected = page == navigation.page
                        Button { select(page) } label: {
                            HStack(spacing: 9) {
                                Image(systemName: page.icon.0).font(.system(size: 12, weight: .semibold))
                                    .foregroundStyle(.white).frame(width: 21, height: 21)
                                    .background(page.icon.1.gradient, in: RoundedRectangle(cornerRadius: 5.5))
                                    .overlay(RoundedRectangle(cornerRadius: 5.5).strokeBorder(.white.opacity(0.18)))
                                Text(page.rawValue).fontWeight(selected ? .semibold : .regular)
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 9).frame(height: 33)
                            .background(Color.softFill.opacity(selected ? 0.79 : hover == page ? 0.4 : 0), in: RoundedRectangle(cornerRadius: 9))
                            .contentShape(Rectangle())
                        }
                        .onHover { hover = $0 ? page : nil }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                        .padding(.top, query.isEmpty && [.permissions,.sessions].contains(page) ? 13 : 0)
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
        .padding(.horizontal, 11).frame(width: 205)
        .background(Color.sideBase)
    }

    private func select(_ page: SettingsPage) {
        navigation.select(page)
        query = ""
        searching = false
    }
}
