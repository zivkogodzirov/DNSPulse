import Combine
import Foundation
import Testing
@testable import DNSPulse

@Suite("Saved files", .serialized)
final class SavedFileTests {
    /// A folder of the tests' own, so they never get near your saved tests. The app reads this setting only once, so it's
    /// the same folder for every test here.
    private static let folder: URL = {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("DNSPulseTests-\(UUID().uuidString)", isDirectory: true)
        setenv("DNSPULSE_DATA_DIR", folder.path, 1)
        return folder
    }()

    init() throws {
        let folder = Self.folder
        try #require(SavedFile.folder.path == folder.path)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: Self.folder)
    }

    @Test("One damaged test doesn't take the others with it")
    func damagedEntry() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        let good = String(decoding: try encoder.encode(BenchmarkRun.made(Racer("Fast", 10), Racer("Slow", 30))), as: UTF8.self)
        let file = Data("[\(good), {\"rounds\": \"damaged\"}, \(good)]".utf8)
        try file.write(to: Self.folder.appendingPathComponent("history.json"))

        let loaded = SavedFile.loadList(of: BenchmarkRun.self, from: "history.json")
        #expect(loaded.value?.map { $0.winner(by: .score)?.name } == ["Fast", "Fast"])
        #expect(loaded.problem?.skipped == 1)
        // The file is kept as it was, too.
        let copy = try #require(loaded.problem?.copy)
        #expect(try Data(contentsOf: copy) == file)
    }

    @Test("A file that can't be read at all is kept before a new one takes its place")
    func damagedFile() throws {
        let file = Data("[{\"rounds\": 5, \"mo".utf8)
        try file.write(to: Self.folder.appendingPathComponent("history.json"))

        let loaded = SavedFile.loadList(of: BenchmarkRun.self, from: "history.json")
        #expect(loaded.value == nil)
        let copy = try #require(loaded.problem?.copy)
        #expect(try Data(contentsOf: copy) == file)
    }

    @Test("A test saved by version 1.0.0 still opens")
    func firstVersion() throws {
        try Data(Self.savedByVersion1.utf8).write(to: Self.folder.appendingPathComponent("history.json"))

        let loaded = SavedFile.loadList(of: BenchmarkRun.self, from: "history.json")
        #expect(loaded.problem == nil)
        let run = try #require(loaded.value?.first)
        #expect(run.results.map(\.name) == ["Cloudflare", "Google Public DNS"])
        #expect(run.results.map(\.latencies) == [[11.5, 12.5], [14.5]])
        #expect(run.results.map(\.timeouts) == [0, 1])
        #expect(run.winner(by: .score)?.name == "Cloudflare")
        #expect(!run.destinations.isChecked)
    }

    @MainActor
    @Test("A change made just before you quit is saved")
    func quitting() {
        final class Store: ObservableObject {
            @Published var names = ["Before"]
        }
        let store = Store()
        var subscriptions = Set<AnyCancellable>()
        SavedFile.autosave(store.$names, to: "names.json", in: &subscriptions)
        store.names = ["After"]
        SavedFile.saveAllNow()
        #expect(SavedFile.loadList(of: String.self, from: "names.json").value == ["After"])
    }

    private static let savedByVersion1 = """
        [{"date":"2026-10-14T17:46:40Z","domains":["example.com","example.org"],"duration":12.5,\
        "id":"DB55BA05-C9CE-4845-9472-F54676F73651","interceptionDetected":false,"mode":"realWorld","recordType":"A","results":[\
        {"address":"1.1.1.1","colorHex":"#F38020","domainStats":{"example.com":{"failures":0,"successes":1,"sum":11.5},\
        "example.org":{"failures":0,"successes":1,"sum":12.5}},"id":"074B0150-6C4C-4838-B160-461D233AC8D4","isSystem":false,\
        "latencies":[11.5,12.5],"name":"Cloudflare","networkErrors":0,"nxdomain":0,"proto":"udp","provider":"Cloudflare",\
        "roundStats":[{"failures":0,"successes":2,"sum":24}],"serverErrors":0,"timeoutMs":2000,"timeouts":0},\
        {"address":"8.8.8.8","colorHex":"#F38020","domainStats":{"example.com":{"failures":0,"successes":1,"sum":14.5},\
        "example.org":{"failures":1,"successes":0,"sum":0}},"id":"7A1A799C-21C7-4651-B20F-D55E0DAF3E61","isSystem":false,\
        "latencies":[14.5],"name":"Google Public DNS","networkErrors":0,"nxdomain":0,"proto":"udp","provider":"Google Public DNS",\
        "roundStats":[{"failures":1,"successes":1,"sum":14.5}],"serverErrors":0,"timeoutMs":2000,"timeouts":1}],\
        "rounds":1,"status":"completed","timeoutMs":2000}]
        """
}
