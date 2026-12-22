import Foundation

/// Lookups sent at the same moment, one to each server, so every server sees the same network conditions. In a test
/// they're all for the same website; a retest asks each server for the websites it failed on.
struct BenchmarkTurn: Sendable {
    struct Lookup: Sendable {
        let target: ProbeTarget
        let domain: String
    }

    let round: Int
    /// In random order: the first to leave can get its answer up to a millisecond sooner, so with a fixed order the same
    /// server would have that head start every time.
    let lookups: [Lookup]

    init(round: Int, lookups: [Lookup]) {
        self.round = round
        self.lookups = lookups.shuffled()
    }
}

/// Runs a test's turns, `parallelism` at a time and at least the test's pause apart, for the app and the command line.
///
/// Two things would spoil a test, so the runner deals with both:
/// - A server that doesn't answer would make every turn last a whole timeout. A turn gives up its place after
///   `turnTime`, so the next one starts while the slow lookups are still waiting.
/// - When the network goes away for a moment, every server loses the lookups on their way, which says nothing about the
///   servers. So when all those that can tell (see `witnesses`) fall silent at once, the runner waits until one answers
///   again, then repeats the turns that lost lookups in the silence.
enum LookupRunner {
    enum Event: Sendable {
        /// Every lookup of a turn is back, answered or not.
        case finished([BenchmarkSample])
        /// The servers all fell silent and stay so, so the test waits for the network.
        case waiting
        /// A server answers again. `offline` is how many seconds the network was gone, or 0 when it turned out to be
        /// there all along and only the websites didn't answer.
        case resumed(offline: TimeInterval)
        /// The network didn't come back, so the rest of the test can't run. Always the last event.
        case gaveUp
    }

    static let turnTime: TimeInterval = 0.5
    /// Silence this long, with at least two turns waiting all that time, is the network's and not a slow website's. On a
    /// slow network, where every answer takes long, it's a few times the quickest answer instead.
    static let suspiciousSilence: TimeInterval = 0.5
    /// Silent servers are asked for a name they all know, so when none answers for this long, the network is gone.
    static let goneAfter: TimeInterval = 1
    static let longestWait: TimeInterval = 60
    /// A turn lost in a silence is repeated at most this often, in case it's the websites that don't answer.
    static let maxRepeats = 2

    static func run(_ turns: [BenchmarkTurn], config: BenchmarkConfig, isPlainIntercepted: Bool) -> AsyncStream<Event> {
        AsyncStream { stream in
            let task = Task(priority: .userInitiated) {
                await run(turns, config: config, isPlainIntercepted: isPlainIntercepted) { stream.yield($0) }
                stream.finish()
            }
            stream.onTermination = { _ in task.cancel() }
        }
    }

    /// The servers whose silence means the internet is gone. Your router, and whatever answers all plain DNS where it's
    /// intercepted, may go on answering from memory without it, so they count only when the others are too few: at least
    /// two companies must run those, as one can have a problem of its own.
    private static func witnesses(among targets: [ProbeTarget], isPlainIntercepted: Bool) -> [ProbeTarget] {
        let outside = targets.filter { !$0.isLocal }
        let direct = isPlainIntercepted ? outside.filter { !$0.isPlain } : outside
        return [direct, outside].first { Set($0.map(\.provider)).count > 1 } ?? targets
    }

    private enum Step: Sendable {
        case start(Int)
        case lookedUp(Int, BenchmarkSample, at: UInt64)
        case timeUp(Int)
        /// When a server answered again and whether the network had been gone, or nil if none did.
        case networkChecked((time: UInt64, wasGone: Bool)?)
    }

    private struct RunningTurn {
        let turn: BenchmarkTurn
        let repeats: Int
        /// None of the servers it asks that tell whether the network is there has answered yet.
        var isWaiting: Bool
        var startedAt: UInt64?
        var finishedAt: UInt64 = 0
        var samples: [BenchmarkSample] = []
        var hasPlace = true

        var isFinished: Bool { samples.count == turn.lookups.count }
        var hasLosses: Bool { samples.contains { !$0.result.isAnswer } }
    }

    private static func run(_ turns: [BenchmarkTurn], config: BenchmarkConfig, isPlainIntercepted: Bool,
                            report: @escaping @Sendable (Event) -> Void) async {
        let targets = Array(Dictionary(turns.flatMap(\.lookups).map { ($0.target.serverID, $0.target) },
                                       uniquingKeysWith: { first, _ in first }).values)
        let witnesses = witnesses(among: targets, isPlainIntercepted: isPlainIntercepted)
        let witnessIDs = Set(witnesses.map(\.serverID))
        // With one server, its own silence can't be told from the network's.
        let watchesNetwork = witnesses.count > 1

        await withTaskGroup(of: Step.self) { group in
            var queue = ArraySlice(turns.map { (turn: $0, repeats: 0) })
            var running: [Int: RunningTurn] = [:]
            var placesTaken = 0
            var nextID = 0
            var nextStart = now()
            var lastAnswer = now()
            var quickestAnswer: UInt64?
            var silences: [ClosedRange<UInt64>] = []
            var waitingSince: UInt64?

            func begin(_ id: Int) {
                guard let turn = running[id]?.turn else { return }
                running[id]?.startedAt = now()
                for lookup in turn.lookups {
                    group.addTask {
                        let (sample, answeredAt) = await BenchmarkCore.perform(lookup, round: turn.round, config: config)
                        return .lookedUp(id, sample, at: answeredAt)
                    }
                }
                group.addTask {
                    await sleep(until: now() + nanoseconds(turnTime))
                    return .timeUp(id)
                }
            }

            func startTurns() {
                while waitingSince == nil, placesTaken < config.parallelism, let next = queue.popFirst() {
                    let id = nextID
                    nextID += 1
                    running[id] = RunningTurn(turn: next.turn, repeats: next.repeats,
                                              isWaiting: next.turn.lookups.contains { witnessIDs.contains($0.target.serverID) })
                    placesTaken += 1
                    let start = max(now(), nextStart)
                    nextStart = start + UInt64(config.delayMs) * 1_000_000
                    if start <= now() {
                        begin(id)
                    } else {
                        group.addTask {
                            await sleep(until: start)
                            return .start(id)
                        }
                    }
                }
            }

            func leavePlace(_ id: Int) {
                guard running[id]?.hasPlace == true else { return }
                running[id]?.hasPlace = false
                placesTaken -= 1
            }

            func remove(_ id: Int) {
                leavePlace(id)
                running[id] = nil
            }

            func isSilent(since start: UInt64, until end: UInt64) -> Bool {
                let limit = quickestAnswer.map { max(nanoseconds(suspiciousSilence), 3 * $0) } ?? nanoseconds(config.timeout)
                guard watchesNetwork, end >= start + limit else { return false }
                return running.values.filter { turn in turn.isWaiting && turn.startedAt.map { end >= $0 + limit } == true }.count >= 2
            }

            func handle(_ step: Step) {
                switch step {
                case .start(let id):
                    if waitingSince == nil {
                        begin(id)
                    } else if let turn = running.removeValue(forKey: id) {
                        placesTaken -= 1
                        queue.insert((turn.turn, turn.repeats), at: queue.startIndex)
                    }
                case .lookedUp(let id, let sample, let time):
                    running[id]?.samples.append(sample)
                    if sample.result.isAnswer, witnessIDs.contains(sample.serverID) {
                        if let turn = running[id], turn.isWaiting, let startedAt = turn.startedAt {
                            quickestAnswer = min(quickestAnswer ?? .max, time - startedAt)
                        }
                        running[id]?.isWaiting = false
                        if isSilent(since: lastAnswer, until: time) { silences.append(lastAnswer...time) }
                        lastAnswer = max(lastAnswer, time)
                    }
                    if running[id]?.isFinished == true {
                        running[id]?.finishedAt = time
                        // Without a network lookups can fail at once, and a few hundred turns with them. So a turn
                        // without an answer keeps its place for the whole `turnTime`, long enough to notice the silence.
                        if !watchesNetwork || running[id]?.isWaiting == false { leavePlace(id) }
                    }
                case .timeUp(let id):
                    leavePlace(id)
                case .networkChecked(let answer):
                    guard let answer, let since = waitingSince else { return }
                    if answer.time > lastAnswer { silences.append(lastAnswer...answer.time) }
                    lastAnswer = max(lastAnswer, now())
                    waitingSince = nil
                    report(.resumed(offline: answer.wasGone && answer.time > since ? Double(answer.time - since) / 1_000_000_000 : 0))
                }
            }

            /// Reports the finished turns, or repeats those that lost lookups in a silence. One with losses is held
            /// back until another answer comes in, as the silence that cost it them may have only just begun.
            func settle() {
                for id in running.keys.sorted() {
                    guard let done = running[id], done.isFinished, let startedAt = done.startedAt else { continue }
                    if watchesNetwork, done.hasLosses {
                        let wasSilent = silences.contains { $0.lowerBound < done.finishedAt && $0.upperBound > startedAt }
                        if wasSilent, done.repeats < maxRepeats {
                            remove(id)
                            queue.insert((done.turn, done.repeats + 1), at: queue.startIndex)
                            continue
                        }
                        let isMoreComing = waitingSince != nil || !queue.isEmpty || running.values.contains { !$0.isFinished || $0.hasPlace }
                        if !wasSilent, lastAnswer <= done.finishedAt, isMoreComing { continue }
                    }
                    remove(id)
                    report(.finished(done.samples))
                }
            }

            startTurns()
            while let step = await group.next() {
                guard !Task.isCancelled else { break }
                if case .networkChecked(nil) = step {
                    report(.gaveUp)
                    break
                }
                handle(step)
                if waitingSince == nil, isSilent(since: lastAnswer, until: now()) {
                    waitingSince = lastAnswer
                    group.addTask {
                        .networkChecked(await waitForNetwork(witnesses, all: targets, config: config) { report(.waiting) })
                    }
                }
                settle()
                startTurns()
                if running.isEmpty, queue.isEmpty { break }
            }
            group.cancelAll()
        }
    }

    /// Asks the witnesses once a second until one answers, and calls `whenGone` if that takes long enough to say that the
    /// network is gone. Returns when one answered and whether the network had been gone, or nil if none did for
    /// `longestWait`. After a real break it opens new connections to all servers, as the old ones may not have survived it.
    private static func waitForNetwork(_ witnesses: [ProbeTarget], all targets: [ProbeTarget], config: BenchmarkConfig,
                                       whenGone: @escaping @Sendable () -> Void) async -> (time: UInt64, wasGone: Bool)? {
        let start = now()
        let answeredAt = await withTaskGroup(of: UInt64?.self) { group in
            group.addTask {
                await sleep(until: start + nanoseconds(goneAfter))
                if !Task.isCancelled { whenGone() }
                return nil
            }
            for second in 0..<Int(longestWait) {
                for target in witnesses {
                    group.addTask {
                        await sleep(until: start + nanoseconds(Double(second)))
                        guard !Task.isCancelled else { return nil }
                        let result = await DNSProber.probe(target, name: BenchmarkCore.warmUpName, type: config.recordType, timeout: config.timeout)
                        return result.isAnswer ? now() : nil
                    }
                }
            }
            for await time in group {
                guard let time else { continue }
                group.cancelAll()
                return Optional(time)
            }
            return nil
        }
        guard let answeredAt, !Task.isCancelled else { return nil }
        let wasGone = answeredAt - start >= nanoseconds(goneAfter)
        if wasGone {
            DoTClient.shared.reset()
            DoHClient.shared.reset()
            _ = await BenchmarkCore.connect(to: targets, config: config)
        }
        return (answeredAt, wasGone)
    }

    private static func now() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    private static func nanoseconds(_ seconds: TimeInterval) -> UInt64 { UInt64(seconds * 1_000_000_000) }

    private static func sleep(until time: UInt64) async {
        let start = now()
        if time > start { try? await Task.sleep(nanoseconds: time - start) }
    }
}
