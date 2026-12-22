import Foundation

// DNS also decides which of a website's servers you connect to: big websites run copies in many places, and the
// answer picks one. A DNS that answers quickly can still send you to a far server. The destination check connects to
// the server each DNS pointed to for each website and compares how near they are.

extension DNSRecordType {
    /// Answers to these lookups are addresses you could connect to.
    var carriesAddresses: Bool { self == .a || self == .aaaa }
}

/// Connection times to the servers a test's answers pointed to (see `DestinationChecker`).
struct DestinationCheck: Codable, Hashable {
    var date = Date()
    /// Best connection time in milliseconds, per address.
    var times: [String: Double] = [:]
    /// Addresses that never connected.
    var unreachable: [String] = []

    var serverCount: Int { times.count + unreachable.count }
    /// Nothing connected, so it says nothing about any server and counts as no check. Never saved any more.
    var isEmpty: Bool { times.isEmpty }
}

/// What the destination check found, per server and website.
struct DestinationReport {
    struct Summary {
        /// Websites with a measured connection.
        let websites: Int
        /// Websites where this server's choice was clearly farther than the nearest any server found.
        let farther: Int
        /// Average milliseconds more than the nearest server, over `websites`.
        let averageExtra: Double

        var nearest: Int { websites - farther }
        /// Farther on more than a couple of websites, and either on at least a fifth of them or by 10 ms or more per
        /// connection on average (a few far-away servers add up).
        var sendsFartherOften: Bool { farther >= 3 && (farther * 5 >= websites || averageExtra >= 10) }
    }

    /// The smallest average extra distance any server has: the yardstick for "farther than the others".
    var leastAverageExtra: Double { summaries.values.map(\.averageExtra).min() ?? 0 }

    /// Worth pointing out: farther often, and by `fartherByMs` or more per connection than the server with the
    /// nearest picks. Every server is farther on some websites, so on its own that says little.
    func sendsFartherThanOthers(_ id: UUID) -> Bool {
        guard let summary = summaries[id] else { return false }
        return summary.sendsFartherOften && summary.averageExtra - leastAverageExtra >= Self.fartherByMs
    }

    /// The server whose picks are nearest on average.
    func nearestOnAverage(among results: [ServerResult]) -> ServerResult? {
        results.filter { summaries[$0.id] != nil }.min { summaries[$0.id]!.averageExtra < summaries[$1.id]!.averageExtra }
    }

    /// A choice counts as farther only when it is both this many milliseconds and this much slower than the
    /// nearest, so the small jitter between two equally near servers doesn't count.
    static let fartherByMs = 5.0
    static let fartherByRatio = 1.3
    /// A new website costs one lookup, then about three trips to its server: connecting, securing the connection and
    /// asking for the page.
    static let tripsPerNewWebsite = 3.0

    let check: DestinationCheck?
    /// Connection time per server and website: the average over the addresses that server gave for it.
    private let times: [UUID: [String: Double]]
    /// Websites where none of a server's addresses connected.
    private let unreachable: [UUID: Set<String>]
    /// The nearest server any DNS found, per website.
    private let nearest: [String: Double]
    let summaries: [UUID: Summary]
    /// The test kept the addresses its answers gave, so it can be checked.
    let canCheck: Bool
    /// Different addresses to connect to.
    let addressCount: Int

    var isChecked: Bool { check != nil }

    init(run: BenchmarkRun) {
        check = run.destinationCheck.flatMap { $0.isEmpty ? nil : $0 }
        let results = run.results
        let addresses = Set(results.flatMap { ($0.destinations ?? [:]).values.flatMap { $0 } })
        canCheck = !addresses.isEmpty
        addressCount = addresses.count

        var times: [UUID: [String: Double]] = [:]
        var unreachable: [UUID: Set<String>] = [:]
        var nearest: [String: Double] = [:]
        if let check {
            for result in results {
                let perSite = Self.siteTimes(of: result, in: check)
                if !perSite.isEmpty { times[result.id] = perSite }
                for (domain, time) in perSite { nearest[domain] = min(nearest[domain] ?? .infinity, time) }
                for (domain, given) in result.destinations ?? [:] where perSite[domain] == nil && given.contains(where: check.unreachable.contains) {
                    unreachable[result.id, default: []].insert(domain)
                }
            }
        }

        var summaries: [UUID: Summary] = [:]
        for (id, perSite) in times {
            var extras: [Double] = []
            var farther = 0
            for (domain, time) in perSite {
                guard let best = nearest[domain] else { continue }
                extras.append(time - best)
                if Self.isFarther(time, than: best) { farther += 1 }
            }
            summaries[id] = Summary(websites: perSite.count, farther: farther,
                                    averageExtra: extras.isEmpty ? 0 : extras.reduce(0, +) / Double(extras.count))
        }

        self.times = times
        self.unreachable = unreachable
        self.nearest = nearest
        self.summaries = summaries
    }

    /// Per website, the time to connect to the server `result` sent you to: the average over the addresses it gave
    /// that connected.
    static func siteTimes(of result: ServerResult, in check: DestinationCheck) -> [String: Double] {
        var times: [String: Double] = [:]
        for (domain, given) in result.destinations ?? [:] {
            let measured = given.compactMap { check.times[$0] }
            if !measured.isEmpty { times[domain] = measured.reduce(0, +) / Double(measured.count) }
        }
        return times
    }

    /// The average time to connect to the servers each result sent you to, over every website that at least one of them
    /// reached. Where a result's own address never connected, it counts as the nearest server plus what that result is
    /// farther on average: leaving the website out would make a DNS look nearer for not reaching a far-away one.
    /// Results that reached nothing aren't included.
    static func connectionTimes(of results: [ServerResult], in check: DestinationCheck) -> [UUID: Double] {
        let times = results.map { siteTimes(of: $0, in: check) }
        let nearest = times.reduce(into: [:]) { $0.merge($1, uniquingKeysWith: min) }
        guard !nearest.isEmpty else { return [:] }
        let base = nearest.values.reduce(0, +) / Double(nearest.count)
        var averages: [UUID: Double] = [:]
        for (result, perSite) in zip(results, times) where !perSite.isEmpty {
            let extra = perSite.reduce(0) { $0 + $1.value - (nearest[$1.key] ?? $1.value) }
            averages[result.id] = base + extra / Double(perSite.count)
        }
        return averages
    }

    static func isFarther(_ time: Double, than nearest: Double) -> Bool {
        time - nearest >= fartherByMs && time >= nearest * fartherByRatio
    }

    /// Milliseconds to connect to the server `server` chose for `domain`; `.infinity` when it never connected, nil when
    /// there's nothing to show (no address kept, or not checked yet).
    func time(_ server: UUID, _ domain: String) -> Double? {
        if let time = times[server]?[domain] { return time }
        return unreachable[server]?.contains(domain) == true ? .infinity : nil
    }

    func nearestTime(_ domain: String) -> Double? { nearest[domain] }

    /// The server with the nearest choices: fewest farther websites, then the smallest average extra.
    func bestServer(among results: [ServerResult]) -> ServerResult? {
        results.filter { (summaries[$0.id]?.websites ?? 0) > 0 }.min { a, b in
            let x = summaries[a.id]!, y = summaries[b.id]!
            let shareA = Double(x.farther) / Double(x.websites), shareB = Double(y.farther) / Double(y.websites)
            return shareA != shareB ? shareA < shareB : x.averageExtra < y.averageExtra
        }
    }
}

extension BenchmarkRun {
    /// Every different address the test's answers gave.
    var destinationAddresses: [String] {
        Array(Set(results.flatMap { ($0.destinations ?? [:]).values.flatMap { $0 } })).sorted()
    }
}

// MARK: - Measuring

/// Times TCP handshakes. A handshake takes one round trip and asks nothing of the website, so it measures how far
/// away the server is and not how busy it is.
enum DestinationProbe {
    /// Milliseconds to connect to `address` on `port`, or nil if it doesn't connect within `timeout`. Blocks, so call it
    /// off the main thread.
    static func connectTime(to address: String, port: UInt16 = 443, timeout: TimeInterval) -> Double? {
        guard let resolved = SocketAddress.resolve(host: address, port: port) else { return nil }
        let fd = socket(resolved.family, SOCK_STREAM, IPPROTO_TCP)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) | O_NONBLOCK)
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))

        let start = DispatchTime.now().uptimeNanoseconds
        let connected = resolved.address.withUnsafeBytes { raw in
            connect(fd, raw.baseAddress!.assumingMemoryBound(to: sockaddr.self), socklen_t(raw.count))
        }
        if connected != 0 {
            guard errno == EINPROGRESS else { return nil }
            var descriptor = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&descriptor, 1, Int32(timeout * 1000)) == 1 else { return nil }
            var error: Int32 = 0
            var length = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &length) == 0, error == 0 else { return nil }
        }
        return Double(DispatchTime.now().uptimeNanoseconds &- start) / 1_000_000
    }

    /// The best of `tries` handshakes, so a passing delay on one doesn't count.
    static func bestConnectTime(to address: String, tries: Int = 3, timeout: TimeInterval = 2) -> Double? {
        var best: Double?
        for _ in 0..<tries {
            guard let time = connectTime(to: address, timeout: timeout) else {
                // One that never connects won't on the next try either; don't wait twice more.
                if best == nil { return nil }
                continue
            }
            best = min(best ?? .infinity, time)
        }
        return best
    }
}

/// Runs destination checks and saves them into the tests they belong to. One instance, so every page sees the
/// same progress.
@MainActor
final class DestinationChecker: ObservableObject {
    static let shared = DestinationChecker()
    /// Servers connected to at once. Low enough not to crowd the connection being measured.
    static let parallelism = 8

    struct Progress: Equatable {
        var tried = 0
        var connected = 0
        var total = 0
        /// Nothing connects any more, so the check waits for the network.
        var isWaiting = false

        var fraction: Double { total == 0 ? 0 : Double(tried) / Double(total) }
    }

    /// Why a check gave nothing to save.
    enum Problem: Equatable {
        /// None of the servers, `tried` in all, connected.
        case reachedNothing(tried: Int)
        /// The network went away and didn't come back.
        case networkGone
    }

    /// Checks in progress, by test.
    @Published private(set) var progress: [UUID: Progress] = [:]
    /// What went wrong with a test's latest check. Such a check isn't saved.
    @Published private(set) var problems: [UUID: Problem] = [:]
    private var tasks: [UUID: Task<Void, Never>] = [:]

    func isChecking(_ run: BenchmarkRun) -> Bool { tasks[run.id] != nil }

    /// Connects to every address `run` kept and saves the times into the saved copy of the test.
    func check(_ run: BenchmarkRun, store: AppStore) {
        guard tasks[run.id] == nil else { return }
        let addresses = run.destinationAddresses
        guard !addresses.isEmpty else { return }
        let id = run.id
        problems[id] = nil
        progress[id] = Progress(total: addresses.count)
        tasks[id] = Task { [weak store] in
            var times = await connectTimes(to: addresses, for: id)
            // While the network is gone for a moment nothing connects, so the ones that didn't get a second chance.
            let failed = addresses.filter { times[$0] == nil }
            var hasNetwork = true
            if !failed.isEmpty, !times.isEmpty {
                hasNetwork = await waitForNetwork(connectingTo: Array(times.keys), for: id)
                if hasNetwork {
                    progress[id]?.tried = times.count
                    times.merge(await connectTimes(to: failed, for: id)) { first, _ in first }
                }
            }
            tasks[id] = nil
            progress[id] = nil
            guard !Task.isCancelled else { return }
            guard hasNetwork, !times.isEmpty else {
                problems[id] = hasNetwork ? .reachedNothing(tried: addresses.count) : .networkGone
                return
            }
            guard var saved = store?.history.first(where: { $0.id == id }) else { return }
            saved.destinationCheck = DestinationCheck(times: times, unreachable: addresses.filter { times[$0] == nil })
            store?.updateRun(saved)
        }
    }

    /// Milliseconds to connect to each address, `parallelism` at a time. Those that didn't connect are left out.
    private func connectTimes(to addresses: [String], for id: UUID) async -> [String: Double] {
        var times: [String: Double] = [:]
        await withTaskGroup(of: (String, Double?).self) { group in
            var pending = addresses.makeIterator()
            for _ in 0..<Self.parallelism {
                guard let address = pending.next() else { break }
                group.addTask { (address, await Self.measure(address)) }
            }
            for await (address, time) in group {
                times[address] = time
                progress[id]?.tried += 1
                progress[id]?.connected += time == nil ? 0 : 1
                if Task.isCancelled {
                    group.cancelAll()
                    continue
                }
                if let address = pending.next() {
                    group.addTask { (address, await Self.measure(address)) }
                }
            }
        }
        return times
    }

    /// Waits until a server that connected before does so again. Returns false when none does for as long as a test
    /// waits, or when the check is stopped.
    private func waitForNetwork(connectingTo known: [String], for id: UUID) async -> Bool {
        let end = Date().addingTimeInterval(LookupRunner.longestWait)
        var turn = 0
        while !Task.isCancelled {
            if await Self.measure(known[turn % known.count]) != nil {
                progress[id]?.isWaiting = false
                return true
            }
            guard Date() < end else { break }
            progress[id]?.isWaiting = true
            turn += 1
            try? await Task.sleep(nanoseconds: 1_000_000_000)
        }
        return false
    }

    /// After a test someone started, when Settings asks for it and the test kept addresses.
    func checkAfterTest(_ run: BenchmarkRun, store: AppStore, isQuiet: Bool) {
        guard store.settings.checkDestinations, !isQuiet, run.status == .completed else { return }
        check(run, store: store)
    }

    func stop(_ run: BenchmarkRun) {
        tasks[run.id]?.cancel()
    }

    /// A DNS test is starting: its lookups would disturb the connection times, and the check would disturb its lookups.
    func stopAll() {
        tasks.values.forEach { $0.cancel() }
    }

    nonisolated private static func measure(_ address: String) async -> Double? {
        await Task.detached(priority: .userInitiated) { DestinationProbe.bestConnectTime(to: address) }.value
    }
}
