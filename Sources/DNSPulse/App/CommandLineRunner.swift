import Foundation

/// Headless mode: `DNSPulse --cli [--rounds N] [--sites N] [--mode real|cached|uncached] [--all]`
/// Uses the same servers and websites you configured in the app.
enum CommandLineRunner {
    static let usage = """
    DNS Pulse command-line mode

      --cli               run a benchmark in the terminal
      --rounds N          rounds to run (default: your app setting)
      --sites N           only use the first N enabled websites
      --mode MODE         real | cached | uncached
      --all               include servers that are switched off in the app
      --help              show this help
    """

    static func run(_ arguments: [String]) async -> Int32 {
        let options: Options
        do {
            options = try Options(arguments)
        } catch {
            FileHandle.standardError.write(Data("\(error.localizedDescription)\n\n\(usage)\n".utf8))
            return EX_USAGE
        }
        if options.showsHelp {
            print(usage)
            return 0
        }

        var settings = SavedFile.read(AppSettings.self, from: AppStore.Files.settings).value ?? AppSettings()
        if let rounds = options.rounds { settings.rounds = rounds }
        if let mode = options.mode { settings.mode = mode }

        let servers = (SavedFile.readList(of: DNSServer.self, from: AppStore.Files.servers).value ?? DefaultData.servers)
            .filter { options.includesAll || $0.isEnabled }
        var domains = (SavedFile.readList(of: Website.self, from: AppStore.Files.websites).value ?? DefaultData.websites)
            .filter(\.isEnabled).map(\.domain)
        if let limit = options.sites ?? (settings.websiteLimit > 0 ? settings.websiteLimit : nil) {
            domains = Array(domains.prefix(limit))
        }
        guard !servers.isEmpty, !domains.isEmpty else {
            print("Nothing to test: no servers or websites are enabled.")
            return 1
        }

        let config = BenchmarkConfig(settings: settings)
        var results: [UUID: ServerResult] = [:]
        var usable: [ProbeTarget] = []
        for (server, outcome) in await DNSProber.prepare(servers) {
            switch outcome {
            case .success(let target):
                usable.append(target)
                results[server.id] = ServerResult(server: server, address: server.isSystem ? target.resolvedAddress : server.displayAddress, timeoutMs: settings.timeoutMs)
            case .failure(let error):
                print("Skipping \(server.name): \(error.localizedDescription)")
            }
        }

        let isIntercepted = await InterceptionCheck.run()
        if isIntercepted {
            print("⚠️  DNS interception detected: a query sent to \(InterceptionCheck.probeAddress), where no server exists, was answered.")
            print("   Plain (UDP) results measure whatever is intercepting your DNS, not the servers listed. Encrypted (DoT and DoH) results are unaffected.\n")
        }

        let started = Date()
        let silent = await BenchmarkCore.connect(to: usable, config: config)
        for (id, problem) in silent {
            print("Skipping \(results[id]?.name ?? "a server"): \(problem)")
            results[id] = nil
        }
        let targets = usable.filter { silent[$0.serverID] == nil }
        guard !targets.isEmpty else {
            print("No DNS server answered. Check your network, then try again.")
            return 1
        }

        let turns = BenchmarkCore.makeTurns(domains: domains, targets: targets, config: config)
        print("Testing \(Format.count(targets.count, "server")) × \(Format.count(domains.count, "website")) × \(Format.count(config.rounds, "round")) (\(settings.mode.title), \(settings.recordType.rawValue))…")
        /// Runs the turns. Returns false when the network went away and didn't come back.
        func perform(_ turns: [BenchmarkTurn], record: ([BenchmarkSample]) -> Void) async -> Bool {
            for await event in LookupRunner.run(turns, config: config, isPlainIntercepted: isIntercepted) {
                switch event {
                case .finished(let samples): record(samples)
                case .waiting: print("  The servers don't answer. Waiting for the network…")
                case .resumed(let offline):
                    if offline > 0 { print("  The network is back.") }
                case .gaveUp:
                    print("The test stopped because your connection was gone for a minute.")
                    return false
                }
            }
            return true
        }
        guard await perform(BenchmarkCore.makePrimingTurns(domains: domains, targets: targets, config: config), record: { _ in }) else { return 1 }
        var done = 0
        let isComplete = await perform(turns) { samples in
            for sample in samples { results[sample.serverID]?.record(sample) }
            done += 1
            if done % max(1, turns.count / 10) == 0 { print("  \(Int(Double(done) / Double(turns.count) * 100))%") }
        }

        let ranked = FailureCharge.apply(to: Array(results.values)).sorted { $0.score < $1.score }
        print("")
        print(pad("#", 3) + pad("Server", 28) + pad("Address", 20) + pad("Score", 11) + pad("Average", 11) + pad("Median", 11) + pad("Min", 11) + "Answered")
        for (index, result) in ranked.enumerated() {
            let stats = result.stats
            print(pad("\(index + 1)", 3) + pad(result.name, 28) + pad(result.shortAddress, 20)
                + pad(Format.ms(result.score), 11) + pad(Format.ms(stats.mean), 11) + pad(Format.ms(stats.median), 11)
                + pad(Format.ms(stats.minimum), 11) + Format.percent(result.successRate)
                + (result.successes == 0 ? "  (\(result.failureSummary))" : ""))
        }
        print("")
        print("\(isComplete ? "Finished" : "Stopped") after \(Format.duration(Date().timeIntervalSince(started))).")
        return isComplete ? 0 : 1
    }

    /// What the arguments ask for. A mistake is an error, rather than a long test with other settings than expected.
    private struct Options {
        var rounds: Int?
        var sites: Int?
        var mode: TestMode?
        var includesAll = false
        var showsHelp = false

        /// `arguments` starts with the program's own path.
        init(_ arguments: [String]) throws {
            var rest = arguments.dropFirst()
            while let argument = rest.popFirst() {
                switch argument {
                case "--cli": break
                case "--all": includesAll = true
                case "--help": showsHelp = true
                case "--rounds": rounds = try Self.number(rest.popFirst(), for: argument)
                case "--sites": sites = try Self.number(rest.popFirst(), for: argument)
                case "--mode":
                    let modes: [String: TestMode] = ["real": .realWorld, "cached": .cached, "uncached": .uncached]
                    guard let mode = rest.popFirst().flatMap({ modes[$0.lowercased()] }) else {
                        throw UsageError(errorDescription: "--mode needs real, cached or uncached.")
                    }
                    self.mode = mode
                default: throw UsageError(errorDescription: "DNS Pulse doesn't know “\(argument)”.")
                }
            }
        }

        private static func number(_ text: String?, for option: String) throws -> Int {
            guard let number = text.flatMap({ Int($0) }), number >= 1 else {
                throw UsageError(errorDescription: "\(option) needs a whole number, 1 or more.")
            }
            return number
        }
    }

    private struct UsageError: LocalizedError {
        let errorDescription: String?
    }

    private static func pad(_ text: String, _ width: Int) -> String {
        let clipped = text.count >= width ? String(text.prefix(width - 1)) : text
        return clipped.padding(toLength: width, withPad: " ", startingAt: 0)
    }
}
