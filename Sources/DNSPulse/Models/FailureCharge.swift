import Foundation

/// How the score charges failed lookups.
///
/// Every network loses the odd lookup, and with losses that rare, how many a server lost is mostly luck: 0 of 1,000
/// against 5 of 1,000 is no real difference, yet counted as 2-second timeouts it outweighs the speed differences
/// between servers and decides the ranking. So the failures of the servers that lost a usual number of lookups are
/// pooled and charged to each of them at the same rate. Only a server that failed significantly more or less often
/// than the most reliable half of the servers is charged its own rate. That's Fisher's exact test at 5% for the whole
/// test, so at 5% divided by the number of servers for each: at 5% each, one server in twenty would be singled out by
/// bad luck alone.
enum FailureCharge {
    /// How often lookups are lost anyway, at the least, when a few hundred lookups happened not to lose any.
    static let leastUsualRate = 0.002

    static func apply(to results: [ServerResult]) -> [ServerResult] {
        let tested = results.indices.filter { results[$0].attempts > 0 }
        guard tested.count > 1 else { return results }
        let rates = tested.map { results[$0].failureRate }.sorted()
        let median = rates[rates.count / 2]
        let reliableHalf = tested.filter { results[$0].failureRate <= median }
        let usual = tested.filter { index in
            let others = reliableHalf.filter { $0 != index }
            guard !others.isEmpty else { return false }
            let p = Statistics.fisherExactPValue(
                results[index].failures, of: results[index].attempts,
                others.reduce(0) { $0 + results[$1].failures }, of: others.reduce(0) { $0 + results[$1].attempts }
            )
            return p >= 0.05 / Double(tested.count)
        }
        guard !usual.isEmpty else { return results }
        let rate = Double(usual.reduce(0) { $0 + results[$1].failures }) / Double(usual.reduce(0) { $0 + results[$1].attempts })
        var charged = results
        for index in usual { charged[index].chargedFailureRate = rate }
        return charged
    }

    /// The share of lookups that the most reliable half of these servers lose.
    static func usualRate(_ servers: [RetestTally]) -> Double {
        let tested = servers.filter { $0.tried > 0 }.sorted { $0.lost * $1.tried < $1.lost * $0.tried }
        let reliable = tested.prefix((tested.count + 1) / 2)
        guard !reliable.isEmpty else { return leastUsualRate }
        return max(leastUsualRate, Double(reliable.reduce(0) { $0 + $1.lost }) / Double(reliable.reduce(0) { $0 + $1.tried }))
    }
}
