import Foundation

extension ServerResult {
    /// Plain DNS on the standard port at an IP address: something macOS network settings can use as it is.
    var canBeSystemDNS: Bool {
        proto == .udp && !isSystem && DNSSwitcher.isSettableAddress(address)
    }

    /// Servers from the same company share infrastructure, so a backup should come from a different one.
    var providerKey: String { avatarName.trimmingCharacters(in: .whitespaces).lowercased() }
}

extension DNSServer {
    /// Tells companies apart, as `ServerResult.providerKey` does.
    var providerKey: String { avatarName.trimmingCharacters(in: .whitespaces).lowercased() }
}

extension BenchmarkRun {
    /// Whether switching to a plain DNS would gain nothing: this network answers plain DNS itself, whichever server you
    /// pick, and the Mac already gets around that with encrypted DNS.
    func makesPlainPointless(for current: CurrentDNS) -> Bool {
        interceptionDetected == true && current.encrypted != nil
    }

    /// The best answered server from another provider than `main`, so one company's outage doesn't take every lookup down.
    /// It's of the same kind: encrypted DNS for encrypted DNS, and otherwise plain DNS that macOS network settings can use.
    func backup(for main: ServerResult, metric: RankingMetric) -> ServerResult? {
        ranked(by: metric).first { candidate in
            candidate.successes > 0 && candidate.value(for: metric).isFinite
                && candidate.providerKey != main.providerKey
                && (main.proto.isEncrypted ? candidate.proto.isEncrypted : candidate.canBeSystemDNS)
        }
    }
}
