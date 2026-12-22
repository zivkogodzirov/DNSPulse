import Combine
import Foundation

/// Everything the user can customise, saved as JSON in ~/Library/Application Support/DNS Pulse.
@MainActor
final class AppStore: ObservableObject {
    @Published var servers: [DNSServer]
    @Published var websites: [Website]
    @Published var settings: AppSettings
    @Published var history: [BenchmarkRun] = []
    /// Saved files that couldn't be read, in full or in part, until the user has been told.
    @Published var loadProblems: [SavedFile.Problem] = []
    /// Maps a network's earlier fingerprint to its current one (set by NetworkStore), so saved tests stay with a
    /// network whose fingerprint changed.
    var resolveNetworkID: ((String) -> String?)? {
        didSet { updateNetworkIDs() }
    }

    private var subscriptions = Set<AnyCancellable>()

    enum Files {
        static let servers = "servers.json"
        static let websites = "websites.json"
        static let settings = "settings.json"
        static let history = "history.json"
    }

    init() {
        let savedServers = SavedFile.loadList(of: DNSServer.self, from: Files.servers)
        let savedWebsites = SavedFile.loadList(of: Website.self, from: Files.websites)
        let savedSettings = SavedFile.load(AppSettings.self, from: Files.settings)
        servers = savedServers.value ?? DefaultData.servers
        websites = savedWebsites.value ?? DefaultData.websites
        settings = savedSettings.value ?? AppSettings()
        // How many tests to keep was lost with the settings, so none are deleted until someone chooses again.
        if savedSettings.problem != nil { settings.historyLimit = AppSettings.maxHistoryLimit }
        let isUpdated = addNewDefaultServers()

        // Save the default lists on first launch so server and website IDs stay the same from launch to launch
        // (saved results refer to servers by ID), and the settings, which record how current the server list is.
        if savedServers.needsSaving || isUpdated { SavedFile.write(servers, to: Files.servers) }
        if savedWebsites.needsSaving { SavedFile.write(websites, to: Files.websites) }
        if savedSettings.needsSaving || isUpdated { SavedFile.write(settings, to: Files.settings) }

        SavedFile.autosave($servers, to: Files.servers, in: &subscriptions)
        SavedFile.autosave($websites, to: Files.websites, in: &subscriptions)
        SavedFile.autosave($settings, to: Files.settings, in: &subscriptions)

        // History can be large, so load it off the main thread.
        Task {
            let saved = await Task.detached(priority: .userInitiated) {
                SavedFile.loadList(of: BenchmarkRun.self, from: Files.history)
            }.value
            // A short test can finish while a long history is still loading. It's newer than everything in there.
            let isAhead = !history.isEmpty
            history += saved.value ?? []
            if saved.problem != nil || isAhead { SavedFile.write(history, to: Files.history, pretty: false) }
            SavedFile.autosave($history, to: Files.history, pretty: false, in: &subscriptions)
            updateNetworkIDs()
            loadProblems += [savedServers.problem, savedWebsites.problem, savedSettings.problem, saved.problem].compactMap { $0 }
        }
    }

    // MARK: Derived lists

    var enabledServers: [DNSServer] { servers.filter(\.isEnabled) }
    var enabledWebsites: [Website] { websites.filter(\.isEnabled) }

    /// The websites the next test will use, honouring the "websites per run" limit.
    var testDomains: [String] {
        let domains = enabledWebsites.map(\.domain)
        return settings.websiteLimit > 0 ? Array(domains.prefix(settings.websiteLimit)) : domains
    }

    // MARK: Servers

    func upsert(_ server: DNSServer) {
        if let index = servers.firstIndex(where: { $0.id == server.id }) {
            servers[index] = server
        } else {
            servers.append(server)
        }
    }

    func deleteServers(_ ids: Set<UUID>) {
        servers.removeAll { ids.contains($0.id) }
    }

    func setServers(_ ids: Set<UUID>, enabled: Bool) {
        for index in servers.indices where ids.contains(servers[index].id) {
            servers[index].isEnabled = enabled
        }
    }

    /// Adds servers, skipping any that are already in the list. Returns how many were added.
    @discardableResult
    func addServers(_ newServers: [DNSServer]) -> Int {
        var keys = Set(servers.map(\.dedupeKey))
        var added = 0
        for server in newServers where keys.insert(server.dedupeKey).inserted {
            servers.append(server)
            added += 1
        }
        return added
    }

    func resetServers() {
        servers = DefaultData.servers
    }

    func enableEncryptedServers() {
        for index in servers.indices where servers[index].proto.isEncrypted {
            servers[index].isEnabled = true
        }
    }

    /// Gives a list saved by an earlier version the servers added to the defaults since, once, so deleting them
    /// sticks. They go in with the other encrypted servers, before the DoH ones. Returns whether the list was behind.
    private func addNewDefaultServers() -> Bool {
        guard settings.serverCatalog < DefaultData.serverCatalog else { return false }
        var keys = Set(servers.map(\.dedupeKey))
        let added = DefaultData.serversAdded(after: settings.serverCatalog).filter { keys.insert($0.dedupeKey).inserted }
        servers.insert(contentsOf: added, at: servers.firstIndex { $0.proto == .doh } ?? servers.endIndex)
        settings.serverCatalog = DefaultData.serverCatalog
        return true
    }

    // MARK: Websites

    func upsert(_ website: Website) {
        if let index = websites.firstIndex(where: { $0.id == website.id }) {
            websites[index] = website
        } else {
            websites.append(website)
        }
    }

    func deleteWebsites(_ ids: Set<UUID>) {
        websites.removeAll { ids.contains($0.id) }
    }

    func setWebsites(_ ids: Set<UUID>, enabled: Bool) {
        for index in websites.indices where ids.contains(websites[index].id) {
            websites[index].isEnabled = enabled
        }
    }

    func setWebsites(_ ids: Set<UUID>, category: WebsiteCategory) {
        for index in websites.indices where ids.contains(websites[index].id) {
            websites[index].category = category
        }
    }

    /// Adds domains that aren't in the list yet. Returns (added, duplicates).
    @discardableResult
    func addDomains(_ domains: [String], category: WebsiteCategory, enabled: Bool = true) -> (added: Int, duplicates: Int) {
        var existing = Set(websites.map(\.domain))
        var added = 0
        var duplicates = 0
        for domain in domains {
            if existing.insert(domain).inserted {
                websites.append(Website(domain: domain, category: category, isEnabled: enabled))
                added += 1
            } else {
                duplicates += 1
            }
        }
        return (added, duplicates)
    }

    /// Keeps only the top `count` built-in websites switched on. Your own websites are left as they are.
    func enableTopWebsites(_ count: Int) {
        for index in websites.indices {
            guard let rank = websites[index].rank else { continue }
            websites[index].isEnabled = rank <= count
        }
    }

    func resetWebsites() {
        websites = DefaultData.websites
    }

    // MARK: History

    func addRun(_ run: BenchmarkRun) {
        var run = run
        if let id = run.networkID, let current = resolveNetworkID?(id) { run.networkID = current }
        history.removeAll { $0.id == run.id }
        history.insert(run, at: 0)
        trimHistory()
    }

    /// Replaces a saved test with a newer version of it, such as one with its failed lookups retried.
    func updateRun(_ run: BenchmarkRun) {
        guard let index = history.firstIndex(where: { $0.id == run.id }) else { return }
        history[index] = run
    }

    func deleteRuns(_ ids: Set<UUID>) {
        history.removeAll { ids.contains($0.id) }
    }

    /// Points saved tests at their network's current fingerprint (see NetworkStore.apply).
    func updateNetworkIDs() {
        guard let resolveNetworkID else { return }
        var updated = history
        var changed = false
        for index in updated.indices {
            guard let id = updated[index].networkID, let current = resolveNetworkID(id), current != id else { continue }
            updated[index].networkID = current
            changed = true
        }
        if changed { history = updated }
    }

    /// Keeps the newest `historyLimit` tests you started and, separately, the newest `historyLimit` automatic
    /// checks, so background checks never push your own tests out of History.
    private func trimHistory() {
        let kept = newestTests(settings.historyLimit)
        if kept.count < history.count { history.removeAll { !kept.contains($0.id) } }
    }

    private func newestTests(_ limit: Int) -> Set<UUID> {
        let limit = max(1, limit)
        return Set(history.filter { $0.trigger == nil }.prefix(limit).map(\.id))
            .union(history.filter { $0.trigger != nil }.prefix(limit).map(\.id))
    }

    /// How many saved tests keeping only the last `limit` would delete. Settings asks before it does.
    func testsOver(limit: Int) -> Int { history.count - newestTests(limit).count }

    func setHistoryLimit(_ limit: Int) {
        settings.historyLimit = limit
        trimHistory()
    }
}
