import Combine
import Foundation

/// The JSON files in the app's data folder.
///
/// A file that can't be read, in full or in part, is never just replaced: the app uses what it can read, keeps a copy
/// of the file as it was, and tells the user (see `Problem`).
enum SavedFile {
    static let folder: URL = {
        if let override = ProcessInfo.processInfo.environment["DNSPULSE_DATA_DIR"], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("DNS Pulse", isDirectory: true)
    }()

    // MARK: Reading

    /// What reading a file found.
    enum Reading<Value> {
        /// There's no such file yet.
        case missing
        /// `skipped` entries of a list couldn't be read, so `value` is without them.
        case value(Value, skipped: Int)
        case unreadable

        var value: Value? {
            if case .value(let value, _) = self { return value }
            return nil
        }
    }

    static func read<Value: Decodable>(_ type: Value.Type, from file: String) -> Reading<Value> {
        let data: Data
        do {
            data = try Data(contentsOf: folder.appendingPathComponent(file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return .missing
        } catch {
            return .unreadable
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(type, from: data)).map { .value($0, skipped: 0) } ?? .unreadable
    }

    /// Reads a list entry by entry, so one that can't be read doesn't take the others with it.
    static func readList<Element: Decodable>(of type: Element.Type, from file: String) -> Reading<[Element]> {
        switch read([Entry<Element>].self, from: file) {
        case .missing:
            return .missing
        case .unreadable:
            return .unreadable
        case .value(let entries, _):
            let elements = entries.compactMap(\.element)
            if elements.isEmpty, !entries.isEmpty { return .unreadable }
            return .value(elements, skipped: entries.count - elements.count)
        }
    }

    private struct Entry<Element: Decodable>: Decodable {
        let element: Element?

        init(from decoder: Decoder) {
            element = try? Element(from: decoder)
        }
    }

    // MARK: Loading for the app

    /// A file that couldn't be read, in full or in part.
    struct Problem: Identifiable, Sendable {
        let file: String
        /// How many entries could be read; nil when none of the file could be.
        let kept: Int?
        let skipped: Int
        /// The copy of the file as it was.
        let copy: URL?

        var id: String { file }
    }

    struct Loaded<Value> {
        /// Nil when there's no file yet, or none of it could be read.
        let value: Value?
        let problem: Problem?

        /// The file doesn't hold what the app now uses, so that has to be saved.
        var needsSaving: Bool { value == nil || problem != nil }
    }

    /// Reads a file for the app to use and save over, keeping a copy first if it can't be read.
    static func load<Value: Decodable>(_ type: Value.Type, from file: String) -> Loaded<Value> {
        loaded(read(type, from: file), file: file) { _ in 1 }
    }

    /// Like `load`, for a list: keeps a copy too when only some entries can't be read.
    static func loadList<Element: Decodable>(of type: Element.Type, from file: String) -> Loaded<[Element]> {
        loaded(readList(of: type, from: file), file: file, count: \.count)
    }

    private static func loaded<Value>(_ reading: Reading<Value>, file: String, count: (Value) -> Int) -> Loaded<Value> {
        switch reading {
        case .missing:
            return Loaded(value: nil, problem: nil)
        case .value(let value, skipped: 0):
            return Loaded(value: value, problem: nil)
        case .value(let value, let skipped):
            return Loaded(value: value, problem: Problem(file: file, kept: count(value), skipped: skipped, copy: keepCopy(of: file)))
        case .unreadable:
            return Loaded(value: nil, problem: Problem(file: file, kept: nil, skipped: 0, copy: keepCopy(of: file)))
        }
    }

    /// Copies a file under another name in the same folder. If even that fails, moves it there: saving can't replace it then.
    private static func keepCopy(of file: String) -> URL? {
        let original = folder.appendingPathComponent(file)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        let name = "\(original.deletingPathExtension().lastPathComponent) (couldn't be read \(formatter.string(from: Date())))"
        let copy = folder.appendingPathComponent(name).appendingPathExtension(original.pathExtension)
        do {
            try FileManager.default.copyItem(at: original, to: copy)
            return copy
        } catch {
            do {
                try FileManager.default.moveItem(at: original, to: copy)
                return copy
            } catch {
                NSLog("DNS Pulse: could not keep a copy of \(file): \(error.localizedDescription)")
                return nil
            }
        }
    }

    // MARK: Saving

    private static let queue = DispatchQueue(label: "app.dnspulse.store", qos: .utility)

    /// Changes still waiting to be saved, by file.
    @MainActor private static var unsaved: [String: () -> Void] = [:]

    static func write<Value: Encodable>(_ value: Value, to file: String, pretty: Bool = true) {
        queue.async {
            do {
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                let encoder = JSONEncoder()
                encoder.dateEncodingStrategy = .iso8601
                if pretty { encoder.outputFormatting = [.prettyPrinted, .sortedKeys] }
                try encoder.encode(value).write(to: folder.appendingPathComponent(file), options: .atomic)
            } catch {
                NSLog("DNS Pulse: could not save \(file): \(error.localizedDescription)")
            }
        }
    }

    /// Saves a published value shortly after it changes, so a burst of changes is written once.
    @MainActor
    static func autosave<Value: Encodable>(_ publisher: Published<Value>.Publisher, to file: String, pretty: Bool = true,
                                           in subscriptions: inout Set<AnyCancellable>) {
        let changes = publisher.dropFirst()
        changes
            .sink { value in unsaved[file] = { write(value, to: file, pretty: pretty) } }
            .store(in: &subscriptions)
        changes
            .debounce(for: .milliseconds(400), scheduler: DispatchQueue.main)
            .sink { _ in unsaved.removeValue(forKey: file)?() }
            .store(in: &subscriptions)
    }

    /// Saves every change not saved yet and waits until it's on disk. For when the app quits.
    @MainActor
    static func saveAllNow() {
        for save in unsaved.values { save() }
        unsaved = [:]
        queue.sync {}
    }
}
