import AppKit
import SwiftUI

/// Tells the user, once, that something saved couldn't be read, what DNS Pulse goes on with, and where the copy is.
struct SavedFileAlert: ViewModifier {
    @EnvironmentObject private var store: AppStore

    func body(content: Content) -> some View {
        let problems = store.loadProblems
        let copies = problems.compactMap(\.copy)
        content.alert("Some saved data couldn’t be read", isPresented: isPresented) {
            Button("OK") {}
            if !copies.isEmpty {
                Button("Show \(copies.count == 1 ? "the Copy" : "the Copies") in Finder") {
                    NSWorkspace.shared.activateFileViewerSelecting(copies)
                }
            }
        } message: {
            Text(Self.message(for: problems))
        }
    }

    private var isPresented: Binding<Bool> {
        Binding(get: { !store.loadProblems.isEmpty }, set: { if !$0 { store.loadProblems = [] } })
    }

    static func message(for problems: [SavedFile.Problem]) -> String {
        var lines = problems.map(description)
        let copies = problems.compactMap(\.copy).map { "“\($0.lastPathComponent)”" }
        if !copies.isEmpty {
            lines.append("Nothing was deleted: DNS Pulse kept \(copies.count == 1 ? "a copy of the file" : "copies of the files") as \(ListFormatter.localizedString(byJoining: copies)).")
        }
        return lines.joined(separator: "\n\n")
    }

    private static func description(of problem: SavedFile.Problem) -> String {
        guard let kept = problem.kept else {
            switch problem.file {
            case AppStore.Files.history: return "Your saved tests couldn’t be read, so History starts empty."
            case AppStore.Files.servers: return "Your DNS server list couldn’t be read, so the default list is back."
            case AppStore.Files.websites: return "Your website list couldn’t be read, so the default list is back."
            case NetworkStore.file: return "Your network names couldn’t be read, so networks have their automatic names again."
            default: return "Your settings couldn’t be read, so they are back to the defaults, except that History keeps up to \(AppSettings.maxHistoryLimit) tests, so none are deleted."
            }
        }
        let things = switch problem.file {
        case AppStore.Files.history: "saved tests"
        case AppStore.Files.servers: "DNS servers"
        case AppStore.Files.websites: "websites"
        default: "networks"
        }
        return "\(problem.skipped) of your \(kept + problem.skipped) \(things) couldn’t be read. The others are fine."
    }
}
