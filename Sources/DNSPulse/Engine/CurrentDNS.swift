import AppKit
import Combine
import Foundation
import SystemConfiguration

/// The DNS this Mac uses right now: an encrypted DNS when a profile or another app has switched one on for the whole
/// Mac, otherwise the servers in its network settings, which usually come from the router.
struct CurrentDNS: Equatable, Sendable {
    /// While it's on, macOS asks this one instead of the servers in the network settings.
    struct Encrypted: Equatable, Sendable {
        /// As listed in System Settings: "DNS Pulse – Cloudflare DoT".
        let name: String
        let proto: DNSProtocol
        /// As in `DNSServer.address`: the host name for DoT, the https:// URL for DoH.
        let address: String
        /// The IP addresses it's reached at, when the settings list them.
        let serverAddresses: [String]

        var host: String { proto == .doh ? URL(string: address)?.host ?? address : address }
    }

    var encrypted: Encrypted?
    /// The servers in the network settings. macOS asks the first one first.
    var servers: [String] = []
    /// The router supplies those servers, rather than someone having typed them in.
    var isAutomatic = true

    /// How to name it when a test didn't include it.
    var label: String { encrypted?.host ?? servers.first ?? "Current System DNS" }

    // MARK: Finding it among servers and results

    func uses(_ server: DNSServer) -> Bool {
        server.isSystem ? encrypted == nil : isAt(server.displayAddress, over: server.proto)
    }

    /// The results in `run` that measured this DNS. There can be two: once the Mac is set to 1.1.1.1, both Current
    /// System DNS and Cloudflare measure it.
    func results(in run: BenchmarkRun) -> [ServerResult] {
        let same = run.results.filter { isAt($0.address, over: $0.proto) }
        guard same.isEmpty, encrypted == nil, isAutomatic else { return same }
        // Tested on another network, or before the router handed out another address: automatic is still what's in use.
        // Unless a DNS was typed in at the time, which shows as an address people pick rather than one a router gives.
        return run.results.filter { $0.isSystem && !Self.isPicked($0, in: run) }
    }

    /// The result to compare others with: the better one when two measured this DNS. Nil when the test didn't include it.
    func result(in run: BenchmarkRun, by metric: RankingMetric) -> ServerResult? {
        let ids = Set(results(in: run).map(\.id))
        return run.ranked(by: metric).first { ids.contains($0.id) }
    }

    private static let builtInAddresses = Set(DefaultData.servers.filter { $0.proto == .udp && !$0.isSystem }.map(\.address))

    /// The DNS in `result` is one of DNS Pulse's own servers, or was also tested as one of yours.
    private static func isPicked(_ result: ServerResult, in run: BenchmarkRun) -> Bool {
        builtInAddresses.contains(result.address) || run.results.contains { !$0.isSystem && $0.isSameServer(as: result) }
    }

    private func isAt(_ address: String, over proto: DNSProtocol) -> Bool {
        guard let encrypted else {
            return proto == .udp && servers.first.map { DNSSwitcher.normalized([$0]) == DNSSwitcher.normalized([address]) } == true
        }
        guard proto == encrypted.proto else { return false }
        if proto == .dot {
            let (host, port) = DNSProfile.split(address, defaultPort: DNSProtocol.dot.defaultPort)
            return port == DNSProtocol.dot.defaultPort && isSameHost(host, as: encrypted)
        }
        // A path can carry the user's own settings, as with NextDNS, so it has to be the same one.
        guard let url = URL(string: address), let used = URL(string: encrypted.address), let host = url.host else { return false }
        return url.path == used.path && url.query == used.query && (url.port ?? 443) == (used.port ?? 443) && isSameHost(host, as: encrypted)
    }

    /// The same name, or another name for the same servers, as one.one.one.one is for 1.1.1.1.
    private func isSameHost(_ host: String, as encrypted: Encrypted) -> Bool {
        if host.caseInsensitiveCompare(encrypted.host) == .orderedSame { return true }
        let used = DNSProfile.serverAddresses(forHost: encrypted.host) + encrypted.serverAddresses
        return !Set(used).isDisjoint(with: DNSProfile.serverAddresses(forHost: host))
    }

    // MARK: Reading it from macOS

    /// Usually takes a few milliseconds, but call it off the main thread.
    static func read() -> CurrentDNS {
        var current = CurrentDNS(servers: SystemDNS.servers(maxAge: 0))
        var isFromVPN = false
        if let store = SCDynamicStoreCreate(nil, "DNSPulse" as CFString, nil, nil),
           let global = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
           let service = global["PrimaryService"] as? String {
            let typedIn = SCDynamicStoreCopyValue(store, "Setup:/Network/Service/\(service)/DNS" as CFString) as? [String: Any]
            current.isAutomatic = (typedIn?["ServerAddresses"] as? [String] ?? []).isEmpty
            let interface = global["PrimaryInterface"] as? String ?? ""
            isFromVPN = ["utun", "ipsec", "ppp"].contains(where: interface.hasPrefix)
                && SCDynamicStoreCopyValue(store, "State:/Network/Service/\(service)/DNS" as CFString) != nil
        }
        // A VPN's own DNS goes before an encrypted one.
        if !isFromVPN { current.encrypted = SystemEncryptedDNS.read() }
        return current
    }
}

/// Finds the encrypted DNS that's switched on for the whole Mac. macOS has no public way to ask for one that a profile or
/// another app set up, so this reads the file macOS keeps them in, which needs no password. The file's format isn't
/// documented: if it can't be read, the installed profiles are read instead, though they don't say if they're switched on.
enum SystemEncryptedDNS {
    static let settingsFile = URL(fileURLWithPath: "/Library/Preferences/com.apple.networkextension.plist")

    static func read(from file: URL = settingsFile) -> CurrentDNS.Encrypted? {
        do {
            return try switchedOn(in: file)
        } catch {
            return installedProfile()
        }
    }

    // MARK: The settings file

    /// The file is an archive of macOS's own objects. These stand in for them and take only what's needed here.
    @objc(DNSPulseNetworkConfiguration)
    private final class Configuration: NSObject, NSCoding {
        let name: String
        let dns: SettingsBundle?

        init?(coder: NSCoder) {
            name = coder.decodeObject(forKey: "Name") as? String ?? "Encrypted DNS"
            dns = coder.decodeObject(forKey: "DNSSettings") as? SettingsBundle
        }

        func encode(with coder: NSCoder) {}
    }

    @objc(DNSPulseDNSSettingsBundle)
    private final class SettingsBundle: NSObject, NSCoding {
        let isOn: Bool
        let settings: Settings?

        init?(coder: NSCoder) {
            guard coder.containsValue(forKey: "Enabled"), coder.containsValue(forKey: "Settings") else {
                coder.failWithError(CocoaError(.coderReadCorrupt))
                return nil
            }
            isOn = coder.decodeBool(forKey: "Enabled")
            settings = coder.decodeObject(forKey: "Settings") as? Settings
        }

        func encode(with coder: NSCoder) {}
    }

    @objc(DNSPulseDNSSettings)
    private final class Settings: NSObject, NSCoding {
        let serverName: String?
        let serverURL: URL?
        let addresses: [String]

        init?(coder: NSCoder) {
            serverName = coder.decodeObject(forKey: "ServerName") as? String
            serverURL = coder.decodeObject(forKey: "ServerURL") as? URL
            addresses = coder.decodeObject(forKey: "Servers") as? [String] ?? []
        }

        func encode(with coder: NSCoder) {}
    }

    private static func switchedOn(in file: URL) throws -> CurrentDNS.Encrypted? {
        let data = try Data(contentsOf: file)
        guard let archive = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let top = archive["$top"] as? [String: Any] else { throw CocoaError(.coderReadCorrupt) }
        let reader = try NSKeyedUnarchiver(forReadingFrom: data)
        defer { reader.finishDecoding() }
        reader.requiresSecureCoding = false
        reader.setClass(Configuration.self, forClassName: "NEConfiguration")
        reader.setClass(SettingsBundle.self, forClassName: "NEDNSSettingsBundle")
        for name in ["NEDNSSettings", "NEDNSOverTLSSettings", "NEDNSOverHTTPSSettings"] {
            reader.setClass(Settings.self, forClassName: name)
        }
        // Each VPN, filter or DNS setting is listed under its own UUID.
        let configurations = top.keys.filter { UUID(uuidString: $0) != nil }.sorted().map { reader.decodeObject(forKey: $0) as? Configuration }
        if let error = reader.error { throw error }
        return configurations.lazy.compactMap { $0 }.compactMap { configuration in
            guard let dns = configuration.dns, dns.isOn, let settings = dns.settings else { return nil }
            return encrypted(name: configuration.name, serverName: settings.serverName, serverURL: settings.serverURL?.absoluteString,
                             addresses: settings.addresses)
        }.first
    }

    // MARK: The installed profiles

    private static func installedProfile() -> CurrentDNS.Encrypted? {
        guard let text = DNSSwitcher.run("/usr/sbin/system_profiler", ["SPConfigurationProfileDataType", "-json"]),
              let report = try? JSONSerialization.jsonObject(with: Data(text.utf8)) else { return nil }
        return payload(in: report)
    }

    /// Sections hold profiles, and profiles hold payloads, all listed under "_items".
    static func payload(in report: Any) -> CurrentDNS.Encrypted? {
        if let list = report as? [Any] { return list.lazy.compactMap(payload).first }
        guard let item = report as? [String: Any] else { return nil }
        if item["_name"] as? String == "com.apple.dnsSettings.managed", let text = item["spconfigprofile_payload_data"] as? String,
           let content = try? PropertyListSerialization.propertyList(from: Data(text.utf8), format: nil) as? [String: Any],
           let settings = content["DNSSettings"] as? [String: Any] {
            return encrypted(name: item["spconfigprofile_payload_display_name"] as? String ?? "Encrypted DNS",
                             serverName: settings["ServerName"] as? String, serverURL: settings["ServerURL"] as? String,
                             addresses: settings["ServerAddresses"] as? [String] ?? [])
        }
        return (item["_items"] ?? item["SPConfigurationProfileDataType"]).flatMap(payload)
    }

    private static func encrypted(name: String, serverName: String?, serverURL: String?, addresses: [String]) -> CurrentDNS.Encrypted? {
        if let serverURL { return CurrentDNS.Encrypted(name: name, proto: .doh, address: serverURL, serverAddresses: addresses) }
        return serverName.map { CurrentDNS.Encrypted(name: name, proto: .dot, address: $0, serverAddresses: addresses) }
    }
}

/// Follows the DNS this Mac uses, so every page goes by the same one: changes made in DNS Pulse, on the network, and in
/// System Settings, which are noticed on coming back to DNS Pulse.
@MainActor
final class CurrentDNSMonitor: ObservableObject {
    static let shared = CurrentDNSMonitor()

    @Published private(set) var current = CurrentDNS()
    private var latestRead = 0
    private var dynamicStore: SCDynamicStore?
    private var activation: AnyCancellable?

    private init() {
        activation = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { _ in CurrentDNSMonitor.refreshShared() }
        let callback: SCDynamicStoreCallBack = { _, _, _ in
            MainActor.assumeIsolated { CurrentDNSMonitor.refreshShared() }
        }
        if let store = SCDynamicStoreCreate(nil, "DNSPulse.dns" as CFString, callback, nil) {
            SCDynamicStoreSetNotificationKeys(store, ["State:/Network/Global/DNS", "State:/Network/Global/IPv4"] as CFArray, nil)
            SCDynamicStoreSetDispatchQueue(store, .main)
            dynamicStore = store
        }
        Task { await refresh() }
    }

    func refresh() async {
        latestRead += 1
        let read = latestRead
        let now = await Task.detached(priority: .userInitiated) { CurrentDNS.read() }.value
        // Two reads can finish out of order; only the latest one counts.
        if read == latestRead, now != current { current = now }
    }

    private static func refreshShared() {
        Task { await shared.refresh() }
    }
}
