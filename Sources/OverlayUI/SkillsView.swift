import MemoryStore
import SwiftUI

public struct SkillsView: View {
    @ObservedObject var library: SkillLibrary
    let run: (LearnedSkill) -> Void
    public init(library: SkillLibrary, run: @escaping (LearnedSkill) -> Void) {
        self.library = library
        self.run = run
    }
    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Learned skills", systemImage: "bolt.fill").font(.title2.bold())
            Text("Verified navigation steps and Autofill patterns stay on this Mac. Review each run before it starts.").foregroundStyle(.secondary)
            if let error = library.error { Text(error).foregroundStyle(.red) }
            List {
                ForEach(library.skills) { skill in
                    HStack {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(skill.goal).bold()
                            Text(skill.steps.map(\.display).joined(separator: " → ")).font(.callout)
                            Text("\(skill.successes) verified · \(skill.failures) failed · \(skill.lastVerified.formatted())")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Review & run") { run(skill) }
                        Button(role: .destructive) { library.remove(skill.id) } label: { Image(systemName: "trash") }
                    }.padding(.vertical, 6)
                }
                if !library.patterns.isEmpty {
                    Section("Autofill patterns") {
                        ForEach(library.patterns, id: \.self) { pattern in
                            HStack {
                                Text(pattern).monospaced()
                                Spacer()
                                Button(role: .destructive) { library.remove(pattern: pattern) } label: { Image(systemName: "trash") }
                            }
                        }
                    }
                }
            }.overlay {
                if library.skills.isEmpty && library.patterns.isEmpty {
                    ContentUnavailableView("No saved skills yet", systemImage: "bolt",
                        description: Text("Try opening an app with Use or applying a file pattern in Autofill."))
                }
            }
        }.padding(20).frame(minWidth: 520, minHeight: 360)
    }
}
