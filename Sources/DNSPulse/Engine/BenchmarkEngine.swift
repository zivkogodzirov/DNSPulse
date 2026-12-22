import AppKit
import Foundation

struct BenchmarkConfig: Sendable {
    var rounds: Int
    var timeout: TimeInterval
    var parallelism: Int
    var delayMs: Int
    var recordType: DNSRecordType
    var mode: TestMode
    var shuffle: Bool

    init(settings: AppSettings) {
        rounds = max(1, settings.rounds)
        timeout = Double(max(100, settings.timeoutMs)) / 1000
        parallelism = max(1, settings.parallelism)
        delayMs = max(0, settings.delayMs)
        recordType = settings.recordType
        mode = settings.mode
        shuffle = settings.shuffle
    }
}

struct BenchmarkSample: Sendable {
    let serverID: UUID
    let round: Int
    let domain: String
    let result: ProbeResult
    /// Says nothing about the server, so it counts neither way (see `BenchmarkCore.isLeftOut`).
    var isLeftOut = false
    /// The addresses the answer gave, when the test keeps them for the destination check.
    var addresses: [String] = []
}

/// The parts of a benchmark that don't touch UI state, shared by the app and the command-line mode.
enum BenchmarkCore {
    /// Neutral name used to open sockets / TLS sessions before timing starts.
    static let warmUpName = "example.com"

    /// One turn per website and round, on every server at the same moment.
    static func makeTurns(domains: [String], targets: [ProbeTarget], config: BenchmarkConfig) -> [BenchmarkTurn] {
        (1...config.rounds).flatMap { round in
            (config.shuffle ? domains.shuffled() : domains).map { domain in
                BenchmarkTurn(round: round, lookups: targets.map { BenchmarkTurn.Lookup(target: $0, domain: domain) })
            }
        }
    }

    /// Cached mode measures answers the servers already have, so each website is looked up once before the timing starts.
    static func makePrimingTurns(domains: [String], targets: [ProbeTarget], config: BenchmarkConfig) -> [BenchmarkTurn] {
        guard config.mode == .cached else { return [] }
        var once = config
        once.rounds = 1
        return makeTurns(domains: domains, targets: targets, config: once)
    }

    static func queryName(for domain: String, mode: TestMode) -> String {
        guard mode == .uncached else { return domain }
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        let label = String((0..<12).map { _ in alphabet.randomElement()! })
        return "\(label).\(domain)"
    }

    /// Answers to real website names carry the addresses the destination check connects to. Uncached mode's made-up
    /// names don't point anywhere real.
    static func keepsAddresses(_ config: BenchmarkConfig) -> Bool {
        config.mode != .uncached && config.recordType.carriesAddresses
    }

    /// Looks up one website on one server. Also returns when the answer came, or when waiting for it ended.
    static func perform(_ lookup: BenchmarkTurn.Lookup, round: Int, config: BenchmarkConfig) async -> (sample: BenchmarkSample, time: UInt64) {
        let target = lookup.target
        let name = queryName(for: lookup.domain, mode: config.mode)
        var (result, addresses) = keepsAddresses(config)
            ? await DNSProber.probeKeepingAddresses(target, name: name, type: config.recordType, timeout: config.timeout)
            : (await DNSProber.probe(target, name: name, type: config.recordType, timeout: config.timeout), [])
        let time = DispatchTime.now().uptimeNanoseconds
        // Cut off when the network came back and `LookupRunner` opened new connections, not by stopping the test.
        if result.status == .cancelled, !Task.isCancelled { result = .failure(.networkError, "The network connection was lost") }
        let leftOut = await isLeftOut(result, for: lookup.domain, on: target, config: config)
        return (BenchmarkSample(serverID: target.serverID, round: round, domain: lookup.domain, result: result,
                                isLeftOut: leftOut, addresses: addresses), time)
    }

    /// Uncached mode's made-up names aren't real websites, and some servers refuse them under a few websites (Cloudflare
    /// under cloudflare.com, OpenDNS under discord.com) while answering the website itself. Nobody would ever meet that
    /// failure, so such a lookup is left out. Timeouts and lost connections always count: they aren't about the name.
    private static func isLeftOut(_ result: ProbeResult, for domain: String, on target: ProbeTarget, config: BenchmarkConfig) async -> Bool {
        guard config.mode == .uncached, result.status == .serverError else { return false }
        let real = await DNSProber.probe(target, name: domain, type: config.recordType, timeout: config.timeout)
        return real.status == .ok
    }

    /// Opens the connections the test needs, with as many untimed lookups at once as the test sends. Returns the servers
    /// that didn't answer any of them, not even on a second try, with what went wrong. Testing those would only fill the
    /// results with failures and slow the test down.
    static func connect(to targets: [ProbeTarget], config: BenchmarkConfig) async -> [UUID: String] {
        await withTaskGroup(of: (UUID, String?).self) { group in
            for target in targets {
                group.addTask {
                    var problem: String?
                    for _ in 1...2 {
                        let results = await warmUp(target, config: config)
                        guard !results.contains(where: \.isAnswer), !Task.isCancelled else { return (target.serverID, nil) }
                        problem = results.lazy.compactMap(\.detail).first ?? "No answer, so it wasn't tested"
                    }
                    return (target.serverID, problem)
                }
            }
            var silent: [UUID: String] = [:]
            for await (id, problem) in group { silent[id] = problem }
            return silent
        }
    }

    private static func warmUp(_ target: ProbeTarget, config: BenchmarkConfig) async -> [ProbeResult] {
        await withTaskGroup(of: ProbeResult.self) { group in
            for _ in 0..<config.parallelism {
                group.addTask { await DNSProber.probe(target, name: warmUpName, type: config.recordType, timeout: config.timeout) }
            }
            return await group.reduce(into: []) { $0.append($1) }
        }
    }
}

@MainActor
final class BenchmarkEngine: ObservableObject {
    enum Phase: Equatable {
        case idle, preparing, warmingUp, running, waitingForNetwork, stopping, finished, cancelled
    }

    enum InterceptionState: Equatable {
        case unknown, checking, clean, intercepted
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var interception: InterceptionState = .unknown
    /// The test you started last, once it has results. An automatic check never takes its place.
    @Published private(set) var run: BenchmarkRun?
    /// How far the test has got, published on its own (see `BenchmarkProgress`).
    let progress = BenchmarkProgress()
    /// The latest run is a retest of failed lookups (see `retestFailures`), not a new test.
    @Published private(set) var isRetest = false
    /// What started the automatic check that is running, if one is.
    @Published private(set) var trigger: RunTrigger?
    private(set) var rounds = 1
    @Published private(set) var startedAt: Date?
    @Published private(set) var finishedAt: Date?
    @Published var notice: String?

    /// The network new runs are tagged with (set by NetworkStore).
    var networkProvider: (() -> NetworkProfile?)?
    /// Options for the next `start`, set by `start(store:overrides:)`.
    var pendingOptions = RunOptions()
    private var activeOptions = RunOptions()

    /// Set while the page showing the live results is being scrolled. Those results then stay as they are, so
    /// scrolling stays smooth, and catch up as soon as it stops.
    var holdsResults = false {
        didSet { if oldValue, !holdsResults, isRunning { publishResults() } }
    }

    // Results accumulate here. Progress is published a few times a second; the results, which redraw the whole
    // results page, once a second.
    private var working: BenchmarkRun?
    private var resultIndex: [UUID: Int] = [:]
    private var completedCount = 0
    private var latestDomain = ""
    private var latestRound = 0
    private var retried: [BenchmarkSample] = []
    /// What the interception check found, once it's done.
    private var isIntercepted: Bool?
    /// How long the network was silent during the test, in seconds.
    private var timeOffline: TimeInterval = 0
    private var runTask: Task<Void, Never>?
    private var ticker: Task<Void, Never>?

    var isRunning: Bool {
        switch phase {
        case .preparing, .warmingUp, .running, .waitingForNetwork, .stopping: true
        default: false
        }
    }

    var elapsed: TimeInterval {
        guard let startedAt else { return 0 }
        return (finishedAt ?? Date()).timeIntervalSince(startedAt)
    }

    /// The results on the page are those of the running test, so they still change.
    var isLive: Bool { isRunning && !isRetest && trigger == nil && run != nil }

    /// The test to show: the last one you started, in its saved copy once it's done, as later changes (such as its
    /// connection check) are saved there. Without one, or once that copy is deleted: your newest saved test, or the
    /// newest check when there's no other.
    func shownRun(in history: [BenchmarkRun]) -> BenchmarkRun? {
        if isLive { return run }
        let last = run.flatMap { run in history.first { $0.id == run.id } }
        return last ?? history.first { $0.trigger == nil } ?? history.first
    }

    /// `onFinish` gets the test, or nil when no server answered. It isn't called when the test is stopped before it
    /// measured anything.
    func start(servers: [DNSServer], domains: [String], settings: AppSettings, onFinish: @escaping (BenchmarkRun?) -> Void) {
        guard !isRunning else { return }
        guard !servers.isEmpty else {
            notice = "Turn on at least one DNS server to start a test."
            return
        }
        guard !domains.isEmpty else {
            notice = "Turn on at least one website to start a test."
            return
        }

        isRetest = false
        DestinationChecker.shared.stopAll()
        activeOptions = pendingOptions
        activeOptions.network = networkProvider?()
        trigger = activeOptions.trigger
        if trigger == nil { run = nil }
        prepareToRun()

        let config = BenchmarkConfig(settings: settings)
        rounds = config.rounds
        let timeoutMs = settings.timeoutMs
        let playSound = settings.playSound
        runTask = Task { [weak self] in
            await self?.execute(servers: servers, domains: domains, config: config, timeoutMs: timeoutMs, playSound: playSound, onFinish: onFinish)
        }
    }

    /// Tries a test's failed lookups again with the test's own settings, in case they were a passing problem such as
    /// a Wi-Fi dropout. Answers then replace the failures in that test (see `BenchmarkRun.apply(retest:)`), so its score
    /// and ranking update. The results on screen stay as they are until it finishes, so the page doesn't move under
    /// whoever pressed the button.
    func retestFailures(of run: BenchmarkRun, store: AppStore) {
        guard !isRunning else { return }
        let plan = RetestPlan(run: run, servers: store.servers)
        guard plan.failedLookups > 0 else { return }

        var settings = store.settings
        settings.timeoutMs = run.timeoutMs
        settings.recordType = run.recordType
        settings.mode = run.mode
        let config = BenchmarkConfig(settings: settings)
        let playSound = settings.playSound

        isRetest = true
        DestinationChecker.shared.stopAll()
        activeOptions = RunOptions()
        trigger = nil
        prepareToRun()
        runTask = Task { [weak self, weak store] in
            await self?.executeRetest(plan, of: run, config: config, playSound: playSound) { store?.updateRun($0) }
        }
    }

    func stop() {
        guard isRunning else { return }
        phase = .stopping
        runTask?.cancel()
    }

    /// Checks whether this network hijacks plain DNS. Runs on first launch and before every test.
    func checkInterception() {
        guard interception != .checking else { return }
        interception = .checking
        Task {
            interception = await InterceptionCheck.run() ? .intercepted : .clean
        }
    }

    /// Clears the finished state so the dashboard shows the latest saved result again.
    func dismissResult() {
        guard !isRunning else { return }
        run = nil
        phase = .idle
    }

    private func prepareToRun() {
        // An automatic check leaves the page as it is.
        if trigger == nil { notice = nil }
        holdsResults = false
        phase = .preparing
        working = nil
        completedCount = 0
        latestDomain = ""
        latestRound = 0
        retried = []
        isIntercepted = nil
        timeOffline = 0
        progress.reset()
        startedAt = Date()
        finishedAt = nil
    }

    private func execute(servers: [DNSServer], domains: [String], config: BenchmarkConfig, timeoutMs: Int, playSound: Bool, onFinish: @escaping (BenchmarkRun?) -> Void) async {
        DoHClient.shared.reset()
        DoTClient.shared.reset()
        // Takes a few seconds on a network that doesn't intercept DNS, so it goes on while the test runs.
        async let interceptionKnown: Void = servers.contains { $0.proto == .udp } ? findInterception() : ()
        let prepared = await DNSProber.prepare(servers)
        let usable = prepared.compactMap { try? $0.outcome.get() }
        advance(to: .warmingUp)
        let silent = await BenchmarkCore.connect(to: usable, config: config)
        let targets = usable.filter { silent[$0.serverID] == nil }

        var run = BenchmarkRun(rounds: config.rounds, mode: config.mode, recordType: config.recordType, timeoutMs: timeoutMs, domains: domains)
        activeOptions.tag(&run)
        run.interceptionDetected = isIntercepted
        for (server, outcome) in prepared {
            let result: ServerResult
            switch outcome {
            case .success(let target):
                result = ServerResult(server: server, address: server.isSystem ? target.resolvedAddress : server.displayAddress,
                                      timeoutMs: timeoutMs, problem: silent[server.id])
            case .failure(let error):
                result = ServerResult(server: server, address: server.isSystem ? "Not detected" : server.displayAddress,
                                      timeoutMs: timeoutMs, problem: error.localizedDescription)
            }
            run.add(result)
        }
        resultIndex = Dictionary(run.results.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        working = run

        var isOnline = !targets.isEmpty
        if isOnline {
            let turns = BenchmarkCore.makeTurns(domains: domains, targets: targets, config: config)
            progress.totalLookups = turns.count * targets.count
            isOnline = await perform(BenchmarkCore.makePrimingTurns(domains: domains, targets: targets, config: config), config: config, counts: false)
            if isOnline { isOnline = await perform(turns, config: config) }
            if isOnline { await interceptionKnown }
        } else if !Task.isCancelled, trigger == nil {
            notice = usable.isEmpty
                ? "None of the selected servers could be used. Check their addresses."
                : "No DNS server answered. Check your network, then start the test again."
        }
        finalize(cancelled: Task.isCancelled || !isOnline, playSound: playSound, onFinish: onFinish)
    }

    private func executeRetest(_ plan: RetestPlan, of original: BenchmarkRun, config: BenchmarkConfig, playSound: Bool, onFinish: @escaping (BenchmarkRun) -> Void) async {
        DoHClient.shared.reset()
        DoTClient.shared.reset()
        working = original
        let usable = await DNSProber.prepare(plan.servers).compactMap { try? $0.outcome.get() }
        advance(to: .warmingUp)
        // A server that doesn't answer at all now can't answer its failed lookups either, so they stay.
        let silent = await BenchmarkCore.connect(to: usable, config: config)
        let targets = usable.filter { silent[$0.serverID] == nil }

        var isOnline = !targets.isEmpty
        if isOnline {
            let turns = plan.turns(on: targets)
            progress.totalLookups = turns.reduce(0) { $0 + $1.lookups.count }
            if config.mode == .cached { isOnline = await perform(plan.turns(on: targets, isOnce: true), config: config, counts: false) }
            if isOnline { isOnline = await perform(turns, config: config) }
        } else if !Task.isCancelled {
            notice = "The servers with failed lookups don't answer right now, so nothing was changed."
        }
        // Only a whole retest can tell a passing problem from a server that goes on losing lookups.
        let isDone = isOnline && !Task.isCancelled
        if isDone { working?.apply(retest: retried) }
        finalize(cancelled: !isDone, playSound: playSound) { run in
            if isDone, let run { onFinish(run) }
        }
    }

    private func findInterception() async {
        let found = await InterceptionCheck.run()
        guard !Task.isCancelled else { return }
        isIntercepted = found
        working?.interceptionDetected = found
        interception = found ? .intercepted : .clean
    }

    /// Stop has the last word: a test that is stopping doesn't go on to another phase.
    private func advance(to next: Phase) {
        if !Task.isCancelled { phase = next }
    }

    /// Runs the turns, recording what comes back if they count. Returns false when the network went away and didn't come
    /// back.
    private func perform(_ turns: [BenchmarkTurn], config: BenchmarkConfig, counts: Bool = true) async -> Bool {
        let active: Phase = counts ? .running : .warmingUp
        advance(to: active)
        if counts {
            progress.runningSince = Date()
            startTicker()
        }
        for await event in LookupRunner.run(turns, config: config, isPlainIntercepted: working?.interceptionDetected == true) {
            switch event {
            case .finished(let samples):
                if counts { record(samples) }
            case .waiting:
                advance(to: .waitingForNetwork)
            case .resumed(let offline):
                advance(to: active)
                timeOffline += offline
            case .gaveUp:
                if trigger == nil { notice = "The test stopped because your connection was gone for a minute. Check your network, then start it again." }
                return false
            }
        }
        return true
    }

    private func record(_ samples: [BenchmarkSample]) {
        if isRetest {
            retried += samples
        } else {
            for sample in samples {
                guard let index = resultIndex[sample.serverID] else { continue }
                working?.record(sample, at: index)
            }
        }
        completedCount += samples.count
        if let latest = samples.first {
            latestDomain = latest.domain
            latestRound = latest.round
        }
        // The first results take the place of the previous test's on the page.
        if run == nil { publishResults() }
    }

    private func finalize(cancelled: Bool, playSound: Bool, onFinish: (BenchmarkRun?) -> Void) {
        stopTicker()
        publishProgress()
        finishedAt = Date()
        // Stopped before anything was measured: the page goes back to the results from before.
        guard var finished = working, finished.totalLookups > 0 else {
            if !cancelled, trigger == nil, let working, working.leftOutLookups > 0 {
                notice = "There was nothing to measure. Uncached mode looks up made-up names, and the servers refused those for every website in this test. Add other websites or pick another test mode."
            }
            phase = .idle
            trigger = nil
            if !Task.isCancelled { onFinish(nil) }
            return
        }
        if !isRetest {
            finished.status = cancelled ? .cancelled : .completed
            finished.duration = Date().timeIntervalSince(startedAt ?? Date())
        }
        working = finished
        if trigger == nil {
            run = finished
            phase = cancelled ? .cancelled : .finished
            if !cancelled, timeOffline >= 1 {
                notice = "Your connection was gone for about \(Format.duration(timeOffline)) during this test. DNS Pulse waited, then repeated the lookups that were lost."
            }
        } else {
            phase = .idle
            trigger = nil
        }
        onFinish(finished)
        if !cancelled, !activeOptions.isQuiet {
            if playSound { NSSound(named: "Glass")?.play() }
            if !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
        }
    }

    private func publishResults() {
        guard trigger == nil, !isRetest, let working, working.totalLookups > 0 else { return }
        run = working
    }

    private func publishProgress() {
        progress.update(completed: completedCount, domain: latestDomain, round: latestRound)
    }

    private func startTicker() {
        ticker?.cancel()
        ticker = Task { [weak self] in
            var tick = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 250_000_000)
                tick += 1
                guard let self else { return }
                self.publishProgress()
                if tick % 4 == 0, !self.holdsResults { self.publishResults() }
            }
        }
    }

    private func stopTicker() {
        ticker?.cancel()
        ticker = nil
    }
}

extension BenchmarkEngine {
    /// Starts a test with the enabled servers and websites, or only `onlyServers` when given.
    func start(store: AppStore, onlyServers: Set<UUID>? = nil) {
        let servers = onlyServers.map { ids in store.servers.filter { ids.contains($0.id) } } ?? store.enabledServers
        start(servers: servers, domains: store.testDomains, settings: store.settings) { [weak store] run in
            guard let store, let run else { return }
            store.addRun(run)
            DestinationChecker.shared.checkAfterTest(run, store: store, isQuiet: false)
        }
    }
}

/// How far the running test has got. Published apart from the engine, which every page watches, so that only the few
/// views showing progress redraw a few times a second.
@MainActor
final class BenchmarkProgress: ObservableObject {
    @Published private(set) var completedLookups = 0
    @Published fileprivate(set) var totalLookups = 0
    @Published private(set) var currentDomain = ""
    @Published private(set) var currentRound = 0
    /// When the timed lookups started, after warming up.
    fileprivate(set) var runningSince: Date?

    var fraction: Double {
        totalLookups == 0 ? 0 : min(1, Double(completedLookups) / Double(totalLookups))
    }

    var estimatedRemaining: TimeInterval? {
        guard completedLookups > 0, let runningSince else { return nil }
        let spent = Date().timeIntervalSince(runningSince)
        return spent / Double(completedLookups) * Double(max(0, totalLookups - completedLookups))
    }

    fileprivate func update(completed: Int, domain: String, round: Int) {
        if completedLookups != completed { completedLookups = completed }
        if currentDomain != domain { currentDomain = domain }
        if currentRound != round { currentRound = round }
    }

    fileprivate func reset() {
        update(completed: 0, domain: "", round: 0)
        totalLookups = 0
        runningSince = nil
    }
}
