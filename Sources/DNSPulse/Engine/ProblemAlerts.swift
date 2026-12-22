import AppKit
import Foundation
import UserNotifications

/// Something worth telling the user about after an automatic check.
enum DNSProblem: Equatable {
    /// Your DNS answered in a median `now` ms against a usual `usual` ms (the median of earlier checks).
    case slower(now: Double, usual: Double, dns: String)
    case failures(failed: Int, total: Int, dns: String)
    /// Your DNS couldn't be used at all.
    case unavailable(reason: String)
    case addressChanged(from: String, to: String)
    /// Most other servers were slower too, or missed lookups too, so it's the connection rather than your DNS.
    case slowConnection(now: Double, usual: Double)
    /// `total` is 0 when your DNS didn't answer at all, so it wasn't tested.
    case unreliableConnection(failed: Int, total: Int)

    static let slowdownFactor = 1.5
    /// Differences smaller than this are noise, whatever the ratio (2 ms → 3 ms is not a problem).
    static let minimumSlowdownMs = 5.0
    static let failureThreshold = 0.05
    /// One lost lookup is ordinary packet loss, even in a short check.
    static let minimumFailures = 2
    static let baselineSize = 5
    /// How many earlier checks are needed before "slower than usual" can be judged.
    static let minimumBaseline = 3

    /// Checks an automatic run against the earlier automatic runs on the same network, for the DNS the Mac uses.
    /// `history` is every saved run (it may include `run` itself). Pure, so it can be tested with made-up runs.
    static func find(in run: BenchmarkRun, history: [BenchmarkRun], dns: CurrentDNS) -> [DNSProblem] {
        let tested = dns.results(in: run)
        // Current System DNS when two rows measured it: only that one shows when the DNS changed.
        guard run.trigger != nil, let networkID = run.networkID, let mine = tested.first(where: \.isSystem) ?? tested.first else { return [] }
        let earlier = history
            .filter { $0.id != run.id && $0.trigger != nil && $0.networkID == networkID && $0.status == .completed && $0.date < run.date }
            .sorted { $0.date > $1.date }
        // The other servers tell a problem with your DNS from one with the connection. Where plain DNS is intercepted,
        // the same machine answers for all of it, so only the encrypted ones can.
        let others = run.results.filter { !$0.isSameServer(as: mine) && (run.interceptionDetected != true || $0.proto.isEncrypted) }
        func isShared(_ hasProblem: [Bool]) -> Bool {
            hasProblem.filter { $0 }.count * 2 > hasProblem.count
        }
        /// Whether another server is failing too. Nil for one that never works on this network, such as an IPv6 server
        /// without IPv6, as that says nothing about the connection.
        func isFailing(_ other: ServerResult) -> Bool? {
            if other.wasSetUp { return missesLookups(other) }
            let before = earlier.compactMap { run in run.results.first { $0.isSameServer(as: other) } }
            return before.isEmpty || before.contains { $0.successes > 0 } ? true : nil
        }
        var problems: [DNSProblem] = []

        // Judged on answered lookups only (failures are reported on their own), against earlier checks of the same server.
        if let time = medians(of: mine, in: earlier), isSlowdown(time) {
            problems.append(isShared(others.compactMap { medians(of: $0, in: earlier) }.map(isSlowdown))
                ? .slowConnection(now: time.now, usual: time.usual)
                : .slower(now: time.now, usual: time.usual, dns: mine.nameAsCurrent))
        }

        if !mine.wasSetUp || missesLookups(mine) {
            if isShared(others.compactMap(isFailing)) {
                problems.append(.unreliableConnection(failed: mine.failures, total: mine.attempts))
            } else if mine.wasSetUp {
                problems.append(.failures(failed: mine.failures, total: mine.attempts, dns: mine.nameAsCurrent))
            } else {
                problems.append(.unavailable(reason: mine.lastError ?? "Unknown problem"))
            }
        }

        if mine.isSystem, mine.wasSetUp, let previous = earlier.lazy.compactMap(\.systemResult).first(where: \.wasSetUp),
           !previous.isSameServer(as: mine) {
            problems.append(.addressChanged(from: previous.address, to: mine.address))
        }
        return problems
    }

    /// The median time of `result` and the median it usually has, or nil with too few earlier checks to know.
    private static func medians(of result: ServerResult, in earlier: [BenchmarkRun]) -> (now: Double, usual: Double)? {
        let before = earlier.lazy
            .compactMap { run in run.results.first { $0.isSystem == result.isSystem && $0.wasSetUp && $0.isSameServer(as: result) } }
            .prefix(baselineSize)
            .map(\.stats.median)
            .filter(\.isFinite)
            .sorted()
        guard before.count >= minimumBaseline, result.stats.median.isFinite else { return nil }
        return (result.stats.median, LatencyStats.percentile(before, 0.5))
    }

    private static func isSlowdown(_ time: (now: Double, usual: Double)) -> Bool {
        time.now >= time.usual * slowdownFactor && time.now - time.usual >= minimumSlowdownMs
    }

    private static func missesLookups(_ result: ServerResult) -> Bool {
        result.failures >= minimumFailures && result.failureRate >= failureThreshold
    }

    /// One notification for everything found, or nil when there is nothing to report.
    static func alert(for problems: [DNSProblem], networkName: String?) -> (title: String, body: String)? {
        guard let first = problems.first else { return nil }
        let place = networkName ?? BenchmarkRun.unknownNetworkName
        if problems.count == 1 {
            return (first.title, first.detail(on: place))
        }
        return ("\(problems.count) DNS problems on \(place)", problems.map { $0.detail(on: place) }.joined(separator: " "))
    }

    var title: String {
        switch self {
        case .slower: "Your DNS is slower than usual"
        case .failures: "Your DNS is missing lookups"
        case .unavailable: "Your DNS couldn't be tested"
        case .addressChanged: "Your DNS server changed"
        case .slowConnection: "Your connection is slower than usual"
        case .unreliableConnection: "Your connection is losing lookups"
        }
    }

    func detail(on network: String) -> String {
        switch self {
        case let .slower(now, usual, dns):
            return "Your DNS (\(dns)) typically took \(Format.ms(now)) to answer on \(network), \(String(format: "%.1f", now / usual))× its usual \(Format.ms(usual))."
        case let .failures(failed, total, dns):
            return "Your DNS (\(dns)) failed \(failed) of \(Format.count(total, "lookup")) (\(Format.percent(Double(failed) / Double(total)))) on \(network)."
        case let .unavailable(reason):
            return "DNS Pulse couldn't use your DNS on \(network): \(reason)."
        case let .addressChanged(from, to):
            return "On \(network), your Mac now uses \(to) for DNS instead of \(from). If you didn't change this, check your router or VPN."
        case let .slowConnection(now, usual):
            return "Most DNS servers were slower than usual on \(network), so it's probably your Wi-Fi or internet connection, not your DNS. Lookups typically took \(Format.ms(now)) instead of \(Format.ms(usual))."
        case let .unreliableConnection(failed, total):
            return "Most DNS servers missed lookups on \(network), so it's probably your Wi-Fi or internet connection, not your DNS, which \(total == 0 ? "didn't answer either" : "missed \(failed) of \(total)")."
        }
    }
}

private extension ServerResult {
    /// False when the server couldn't be used at all, e.g. no system DNS was detected.
    var wasSetUp: Bool { !(attempts == 0 && lastError != nil) }
}

// MARK: - Notifications

@MainActor
enum Notifier {
    enum Permission {
        /// This build has no app bundle (e.g. `swift run`), so macOS won't deliver notifications.
        case unavailable
        case notDetermined, denied, allowed
    }

    private static let delegate = NotificationDelegate()

    static var isAvailable: Bool {
        Bundle.main.bundleIdentifier != nil && Bundle.main.bundleURL.pathExtension == "app"
    }

    /// Lets a click on an alert bring DNS Pulse forward. Doesn't ask for permission.
    static func configure() {
        guard isAvailable else { return }
        UNUserNotificationCenter.current().delegate = delegate
    }

    static func permission() async -> Permission {
        guard isAvailable else { return .unavailable }
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized, .provisional: return .allowed
        case .denied: return .denied
        default: return .notDetermined
        }
    }

    /// Asks macOS for permission: when the user turns alerts on or asks again, or when an alert is due and
    /// macOS hasn't asked yet.
    static func requestPermission() async -> Permission {
        guard isAvailable else { return .unavailable }
        configure()
        let granted = (try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])) ?? false
        return granted ? .allowed : await permission()
    }

    static func post(title: String, body: String, id: String) {
        guard isAvailable else { return }
        configure()
        Task {
            // Alerts may have been switched on where macOS couldn't ask (e.g. `swift run`), or the request was ignored.
            var permission = await permission()
            if permission == .notDetermined { permission = await requestPermission() }
            guard permission == .allowed else { return }
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = body
            content.sound = .default
            content.threadIdentifier = "dns-problems"
            let request = UNNotificationRequest(identifier: "dns-problem-\(id)", content: content, trigger: nil)
            try? await UNUserNotificationCenter.current().add(request)
        }
    }

    static func openSystemSettings() {
        let id = Bundle.main.bundleIdentifier ?? ""
        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension?id=\(id)") {
            NSWorkspace.shared.open(url)
        }
    }
}

private final class NotificationDelegate: NSObject, UNUserNotificationCenterDelegate {
    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        await MainActor.run { MainWindow.show() }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.banner, .list, .sound]
    }
}
