import Foundation

/// How one server performed across saved tests.
struct ServerTrackRecord: Equatable {
    fileprivate struct Timing: Equatable {
        var answered = 0
        var total = 0.0
    }

    var tests = 0
    var lookups = 0
    var wins = 0
    /// Tests where the server couldn't even be set up (e.g. a host name that doesn't resolve).
    var setupFailures = 0
    var lastProblem: String?
    var lastTested: Date?
    fileprivate var timings: [TestMode: Timing] = [:]
    /// Mean response time of its answered lookups, comparable between servers (see `compareLikeWithLike`).
    fileprivate(set) var average = Double.infinity
    /// False when it was only in other kinds of tests than the rest, so its average can't be held against theirs.
    fileprivate(set) var isComparable = true

    var answered: Int { timings.values.reduce(0) { $0 + $1.answered } }
    /// Mean response time of every answered lookup, whatever kind of test it was in.
    var plainAverage: Double { answered > 0 ? timings.values.reduce(0) { $0 + $1.total } / Double(answered) : .infinity }
    var successRate: Double { lookups > 0 ? Double(answered) / Double(lookups) : 0 }
    var hasAnswers: Bool { answered > 0 }
    /// Such as "Cached only", for a server that isn't comparable.
    var modesNote: String {
        let modes = TestMode.allCases.filter { timings[$0] != nil }
        return modes.count == 1 ? "\(modes[0].title) only" : "Other test modes"
    }

    /// Builds a record for every server in `servers` that appears in `runs`.
    /// Wins follow `metric`, the same ranking History and the winner banner use.
    static func build(for servers: [DNSServer], from runs: [BenchmarkRun], metric: RankingMetric) -> [UUID: ServerTrackRecord] {
        var currentKey: [UUID: String] = [:]
        var idByKey: [String: UUID] = [:]
        for server in servers {
            currentKey[server.id] = server.matchKey
            if idByKey[server.matchKey] == nil { idByKey[server.matchKey] = server.id }
        }

        var records: [UUID: ServerTrackRecord] = [:]
        /// Lookups per server in each mode, for a server that was in every test.
        var lookupsPerMode: [TestMode: Int] = [:]
        for run in runs {
            lookupsPerMode[run.mode, default: 0] += run.results.map(\.attempts).max() ?? 0
            let ranked = run.ranked(by: metric)
            let answeredCount = ranked.filter { $0.successes > 0 }.count
            let idsInRun = Set(run.results.map(\.id))
            var credited = Set<UUID>()

            for (position, result) in ranked.enumerated() {
                // Same id and still the same endpoint: it's this server. If the address was edited since, the old
                // results belong to a different resolver. Results saved under an id that no longer exists (e.g. after
                // restoring defaults) are matched by address instead, unless that server has its own result here.
                let id: UUID?
                if currentKey[result.id] == result.matchKey {
                    id = result.id
                } else if let fallback = idByKey[result.matchKey], !idsInRun.contains(fallback) {
                    id = fallback
                } else {
                    id = nil
                }
                guard let id, credited.insert(id).inserted else { continue }

                let setupFailed = result.attempts == 0 && result.lastError != nil
                guard result.attempts > 0 || setupFailed else { continue }

                var record = records[id, default: ServerTrackRecord()]
                record.tests += 1
                record.lookups += result.attempts
                if result.successes > 0 {
                    record.timings[run.mode, default: Timing()].answered += result.successes
                    record.timings[run.mode, default: Timing()].total += result.latencies.reduce(0, +)
                }
                if setupFailed {
                    record.setupFailures += 1
                }
                if result.successes == 0, let problem = result.lastError {
                    record.lastProblem = problem
                }
                if result.successes > 0, answeredCount > 1, position == 0 { record.wins += 1 }
                if record.lastTested.map({ run.date > $0 }) ?? true { record.lastTested = run.date }
                records[id] = record
            }
        }
        compareLikeWithLike(&records, lookupsPerMode: lookupsPerMode)
        return records
    }

    /// Sets every record's `average`.
    ///
    /// An Uncached lookup takes every server longer than a Cached one, so a server that was only in Uncached tests would
    /// look slow next to one that wasn't. How much longer shows in the servers that were in both modes. Where no server
    /// links two modes, nothing does: those servers keep their plain average, and the smaller group isn't compared with
    /// the others.
    private static func compareLikeWithLike(_ records: inout [UUID: ServerTrackRecord], lookupsPerMode: [TestMode: Int]) {
        for id in records.keys { records[id]!.average = records[id]!.plainAverage }
        let tested = records.filter(\.value.hasAnswers)
        var linked: [Set<TestMode>] = []
        for record in tested.values {
            let modes = Set(record.timings.keys)
            let touching = linked.filter { !$0.isDisjoint(with: modes) }
            linked.removeAll(where: touching.contains)
            linked.append(touching.reduce(modes) { $0.union($1) })
        }
        // The largest first; the modes' own order settles a tie.
        let groups = linked.map { modes in
            (modes: modes, servers: tested.filter { modes.isSuperset(of: $0.value.timings.keys) },
             lookups: modes.reduce(0) { $0 + (lookupsPerMode[$1] ?? 0) }, order: TestMode.allCases.firstIndex(where: modes.contains) ?? 0)
        }
        .sorted { ($0.servers.count, $0.lookups, $1.order) > ($1.servers.count, $1.lookups, $0.order) }

        for group in groups where group.modes.count > 1 {
            adjust(&records, for: group.servers, lookupsPerMode: lookupsPerMode.filter { group.modes.contains($0.key) })
        }
        for group in groups.dropFirst() {
            for id in group.servers.keys { records[id]!.isComparable = false }
        }
    }

    /// Works out how long each mode takes the average server (a least-squares fit of "server + mode" to what each server
    /// averaged in each mode), and corrects every average to the same mix of modes. A server that was in every test
    /// keeps its plain average.
    private static func adjust(_ records: inout [UUID: ServerTrackRecord], for tested: [UUID: ServerTrackRecord], lookupsPerMode: [TestMode: Int]) {
        var modeTime = lookupsPerMode.mapValues { _ in 0.0 }
        var serverTime = tested.mapValues { _ in 0.0 }
        for _ in 0..<100 {
            for mode in modeTime.keys {
                var total = 0.0, count = 0.0
                for (id, record) in tested {
                    guard let timing = record.timings[mode] else { continue }
                    total += timing.total - Double(timing.answered) * serverTime[id]!
                    count += Double(timing.answered)
                }
                modeTime[mode] = total / count
            }
            for (id, record) in tested {
                let rest = record.timings.reduce(0) { $0 + $1.value.total - Double($1.value.answered) * modeTime[$1.key]! }
                serverTime[id] = rest / Double(record.answered)
            }
        }

        let everyTest = lookupsPerMode.reduce(0) { $0 + Double($1.value) * modeTime[$1.key]! } / Double(lookupsPerMode.values.reduce(0, +))
        for (id, record) in tested {
            let ownTests = record.timings.reduce(0) { $0 + Double($1.value.answered) * modeTime[$1.key]! } / Double(record.answered)
            guard everyTest > 0, ownTests > 0 else { continue }
            let plain = record.plainAverage
            // A mode adds time, so the difference is added or taken away as time. For a server faster than average it's
            // taken away as a share instead, or its average could drop below zero.
            records[id]!.average = everyTest >= ownTests
                ? plain + everyTest - ownTests
                : max(plain - (ownTests - everyTest), plain * everyTest / ownTests)
        }
    }
}

/// Which saved tests the server list summarises.
enum HistoryScope: String, CaseIterable, Identifiable {
    case all, lastFive, lastOne

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all: "All saved tests"
        case .lastFive: "Last 5 tests"
        case .lastOne: "Last test only"
        }
    }

    /// Short label for servers that don't appear in the chosen tests.
    func notTestedLabel(on network: NetworkScope) -> String {
        switch self {
        case .all: network == .thisNetwork ? "Not tested on this network" : "Not tested yet"
        case .lastFive: "Not in last 5 tests"
        case .lastOne: "Not in last test"
        }
    }

    /// The chosen tests in words, e.g. "last 5 tests on this network".
    func summary(on network: NetworkScope) -> String {
        let tests = switch self {
        case .all: "all saved tests"
        case .lastFive: "last 5 tests"
        case .lastOne: network == .thisNetwork ? "last test" : "last test only"
        }
        return network == .thisNetwork ? "\(tests) on this network" : tests
    }

    /// History is stored newest first.
    func runs(from history: [BenchmarkRun]) -> [BenchmarkRun] {
        switch self {
        case .all: history
        case .lastFive: Array(history.prefix(5))
        case .lastOne: Array(history.prefix(1))
        }
    }
}

extension DNSServer {
    /// Links a server to results saved before its ID changed, e.g. after restoring the default list.
    var matchKey: String { isSystem ? "system" : "\(proto.rawValue)|\(displayAddress.lowercased())" }
}

extension ServerResult {
    var matchKey: String { isSystem ? "system" : "\(proto.rawValue)|\(address.lowercased())" }

    /// What texts call it as your current DNS: Current System DNS says nothing about which one it is, so its address.
    var nameAsCurrent: String { isSystem ? address : name }

    /// Whether both measured one server, as Current System DNS and Cloudflare do on a Mac set to 1.1.1.1.
    func isSameServer(as other: ServerResult) -> Bool {
        proto == other.proto && address.caseInsensitiveCompare(other.address) == .orderedSame
    }
}
