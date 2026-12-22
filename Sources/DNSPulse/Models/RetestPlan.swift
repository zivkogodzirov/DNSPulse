import Foundation

/// The failed lookups of a test that can be tried again: each server is asked again for the websites it failed on.
///
/// One more try per failure can't tell a passing problem, such as a Wi-Fi dropout, from a server that always loses one
/// lookup in twenty: both answer nearly every second try. So each server gets enough tries that one that goes on losing
/// lookups is all but sure to lose some again (see `BenchmarkRun.apply(retest:)`).
struct RetestPlan {
    static let maxTriesPerServer = 200

    private struct Asking {
        let server: DNSServer
        /// How often to ask for each website, in the test's order.
        let tries: [(domain: String, count: Int)]
    }

    private var askings: [Asking] = []
    /// Failed lookups that will be tried again.
    private(set) var failedLookups = 0
    /// Failed lookups left out because their server has since been removed or changed.
    private(set) var skippedLookups = 0

    /// The servers to ask, all still in the list at the same address as when they were tested.
    var servers: [DNSServer] { askings.map(\.server) }
    /// Lookups in the whole retest.
    var lookups: Int { askings.reduce(0) { $0 + $1.tries.reduce(0) { $0 + $1.count } } }

    init(run: BenchmarkRun, servers known: [DNSServer]) {
        let byID = Dictionary(known.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for result in run.results where result.failures > 0 {
            guard let server = byID[result.id], server.matchKey == result.matchKey else {
                skippedLookups += result.failures
                continue
            }
            failedLookups += result.failures
            let failed = run.domains.compactMap { domain in
                result.domainStats[domain].flatMap { $0.failures > 0 ? (domain: domain, failures: $0.failures) : nil }
            }
            guard !failed.isEmpty else { continue }
            let total = min(Self.maxTriesPerServer, 8 * result.attempts / result.failures)
            let share = (total + failed.count - 1) / failed.count
            // At least one try per failure, as each needs an answer to take its place.
            askings.append(Asking(server: server, tries: failed.map { ($0.domain, max($0.failures, share)) }))
        }
    }

    /// The retest's turns, each asking every server for the next of its websites, or only once per website for `isOnce`.
    func turns(on targets: [ProbeTarget], isOnce: Bool = false) -> [BenchmarkTurn] {
        let byID = Dictionary(targets.map { ($0.serverID, $0) }, uniquingKeysWith: { first, _ in first })
        let lookups = askings.compactMap { asking in
            byID[asking.server.id].map { target in
                let passes = isOnce ? 1 : asking.tries.map(\.count).max() ?? 0
                return (0..<passes).flatMap { pass in
                    asking.tries.filter { $0.count > pass }.map { BenchmarkTurn.Lookup(target: target, domain: $0.domain) }
                }
            }
        }
        return (0..<(lookups.map(\.count).max() ?? 0)).map { index in
            BenchmarkTurn(round: 1, lookups: lookups.compactMap { index < $0.count ? $0[index] : nil })
        }
    }
}

/// How many of a retest's tries a server lost.
struct RetestTally: Codable, Hashable {
    var tried = 0
    var lost = 0

    /// How well a server that loses `rate` of its lookups explains this tally, as a log-likelihood.
    fileprivate func logLikelihood(of rate: Double) -> Double {
        (lost == 0 ? 0 : Double(lost) * log(rate)) + (tried == lost ? 0 : Double(tried - lost) * log(1 - rate))
    }
}

/// What asking one server again for its failed websites showed.
struct RetestFindings {
    struct Site {
        let domain: String
        var tried = 0
        var lost = 0
        var answers: [BenchmarkSample] = []
        /// Tries that say nothing about the server (see `BenchmarkCore.isLeftOut`).
        var leftOut: [BenchmarkSample] = []
    }

    private(set) var sites: [Site]

    init(samples: [BenchmarkSample]) {
        sites = Dictionary(grouping: samples, by: \.domain).map { domain, samples in
            var site = Site(domain: domain)
            for sample in samples {
                if sample.isLeftOut {
                    site.leftOut.append(sample)
                } else {
                    site.tried += 1
                    if sample.result.status.isSuccess { site.answers.append(sample) } else { site.lost += 1 }
                }
            }
            return site
        }
        .sorted { $0.domain < $1.domain }
    }

    /// The websites whose failures may have passed. One that fails far more often than the others has a problem of its
    /// own: its failures stay, and it says nothing about how many lookups the server loses.
    var answering: [Site] {
        let tried = sites.reduce(0) { $0 + $1.tried }, lost = sites.reduce(0) { $0 + $1.lost }
        return sites.filter { site in
            let others = (lost: lost - site.lost, tried: tried - site.tried)
            guard others.tried > 0, site.lost * others.tried > others.lost * site.tried else { return true }
            return Statistics.fisherExactPValue(site.lost, of: site.tried, others.lost, of: others.tried) >= 0.01
        }
    }

    var tally: RetestTally {
        answering.reduce(into: RetestTally()) {
            $0.tried += $1.tried
            $0.lost += $1.lost
        }
    }

    /// Whether a problem that has passed, leaving the server losing the `usual` share, explains `tally` at least `times`
    /// better than still losing `inTest`, the share it lost in the test.
    static func showsPassed(_ tally: RetestTally, inTest: Double, usual: Double, times: Double) -> Bool {
        usual < inTest && tally.logLikelihood(of: usual) - tally.logLikelihood(of: inTest) >= log(times)
    }

    /// How many of a server's `failed` lookups on answering websites stay, given everything its retests showed.
    ///
    /// None do when it lost nothing, or when a problem that has passed explains the retests at least five times better
    /// than losing as many as in the test. All do when it isn't clearly doing better than in the test. In between, as
    /// many as it loses now.
    static func failuresToKeep(of failed: Int, attempts: Int, tally: RetestTally, usual: Double) -> Int {
        guard tally.tried > 0, attempts > 0 else { return failed }
        guard tally.lost > 0 else { return 0 }
        let inTest = Double(failed) / Double(attempts), now = Double(tally.lost) / Double(tally.tried)
        if showsPassed(tally, inTest: inTest, usual: usual, times: 5) { return 0 }
        guard now < inTest, Statistics.fisherExactPValue(tally.lost, of: tally.tried, failed, of: attempts) < 0.05 else { return failed }
        return min(failed, Int((Double(attempts) * now).rounded()))
    }
}
