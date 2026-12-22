import AppKit
import UniformTypeIdentifiers

/// Saving and loading results and lists.
@MainActor
enum Exporter {
    // MARK: Results

    static func resultsCSV(_ run: BenchmarkRun, metric: RankingMetric) -> String {
        let destinations = run.destinations
        var header = "Rank,Server,Provider,Address,Protocol,Score (ms),Average (ms),Median (ms),Min (ms),95th pct (ms),Max (ms),Jitter (ms),Answered (%),Lookups,Timeouts,Errors"
        if destinations.isChecked {
            header += ",Lookup + connection (ms),Server distance (ms),Websites connected to,Nearest on,Farther on"
        }
        var lines = [header]
        for (index, result) in run.ranked(by: metric).enumerated() {
            let s = result.stats
            var fields = [
                "\(index + 1)", result.name, result.provider, result.address, result.proto.shortTitle,
                number(result.score), number(s.mean), number(s.median), number(s.minimum), number(s.p95), number(s.maximum), number(s.stdDev),
                String(format: "%.2f", result.successRate * 100), "\(result.attempts)", "\(result.timeouts)", "\(result.serverErrors + result.networkErrors)",
            ]
            if destinations.isChecked {
                fields += [number(result.value(for: .lookupAndConnection)), number(result.value(for: .serverDistance))]
                fields += destinations.summaries[result.id].map { ["\($0.websites)", "\($0.nearest)", "\($0.farther)"] } ?? ["", "", ""]
            }
            lines.append(fields.map(csvField).joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func websitesCSV(_ run: BenchmarkRun, metric: RankingMetric) -> String {
        let servers = run.ranked(by: metric)
        // Two servers can have the same name; their addresses tell them apart.
        let titles = servers.map { server in
            servers.filter { $0.name == server.name }.count > 1 ? "\(server.name) (\(server.address))" : server.name
        }
        var lines = [(["Website"] + titles).map(csvField).joined(separator: ",")]
        for domain in run.domains {
            let cells = servers.map { $0.domainStats[domain]?.mean.map(number) ?? "" }
            lines.append(([DomainParser.readable(domain)] + cells).map(csvField).joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    static func summary(_ run: BenchmarkRun, metric: RankingMetric) -> String {
        let metric = run.usableMetric(metric)
        var lines = ["DNS Pulse — \(Format.date(run.date))", run.summaryLine, ""]
        for (index, result) in run.ranked(by: metric).enumerated() {
            let value = result.successes > 0 ? "\(Format.ms(result.value(for: metric))) \(metric.shortTitle), \(Format.percent(result.successRate)) answered" : result.failureSummary
            lines.append(String(format: "%2d. ", index + 1) + "\(result.name) (\(result.address)) — \(value)")
        }
        return lines.joined(separator: "\n")
    }

    static func json(_ run: BenchmarkRun) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return (try? encoder.encode(run)).flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    static func fileName(for run: BenchmarkRun, suffix: String) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        return "DNS Pulse \(formatter.string(from: run.date))\(suffix)"
    }

    // MARK: Lists

    static func serversJSON(_ servers: [DNSServer]) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return (try? encoder.encode(servers)) ?? Data()
    }

    /// Reads servers from an exported JSON file, or from plain text with one server per line:
    /// `1.1.1.1`, `Cloudflare, 1.1.1.1`, `My DoT, tls://dns.example.com` or `My DoH, https://example.com/dns-query`.
    /// `skipped` has the lines, or the names in a JSON file, that came without an address DNS Pulse can use.
    static func parseServers(_ data: Data) -> (servers: [DNSServer], skipped: [String]) {
        if (try? JSONSerialization.jsonObject(with: data)) != nil {
            // Any list of objects decodes, as every field has a default. Only addresses show it's a list of servers.
            let decoded = (try? JSONDecoder().decode([DNSServer].self, from: data)) ?? []
            let servers = decoded.filter(\.hasUsableAddress).map { server in
                var copy = server
                copy.id = UUID()
                if copy.name.isEmpty { copy.name = copy.address }
                return copy
            }
            return (servers, decoded.filter { !$0.hasUsableAddress }.map(\.name))
        }
        var servers: [DNSServer] = []
        var skipped: [String] = []
        for line in (text(from: data) ?? "").components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            if let server = server(in: trimmed) {
                servers.append(server)
            } else if !(servers.isEmpty && skipped.isEmpty && isHeader(trimmed)) {
                skipped.append(trimmed)
            }
        }
        return (servers, skipped)
    }

    /// A spreadsheet's first line often names its columns: "Name,Address".
    private static func isHeader(_ line: String) -> Bool {
        let titles: Set = ["name", "server", "provider", "address", "ip", "ip address", "url", "website", "domain"]
        return fields(in: line).contains { titles.contains($0.text.trimmingCharacters(in: .whitespaces).lowercased()) }
    }

    /// A line's fields, separated by commas, semicolons or tabs. Spreadsheets put quotation marks around some fields:
    /// a separator inside them is part of the text, and two marks stand for one.
    private static func fields(in line: String) -> [(text: String, isQuoted: Bool)] {
        var fields = [(text: "", isQuoted: false)]
        var isInside = false
        var rest = Substring(line)
        while let character = rest.popFirst() {
            let last = fields.count - 1
            if character == "\"", isInside {
                if rest.first == "\"" { fields[last].text.append(rest.removeFirst()) } else { isInside = false }
            } else if character == "\"", fields[last].text.allSatisfy(\.isWhitespace) {
                fields[last] = (text: "", isQuoted: true)
                isInside = true
            } else if !isInside, ",;\t".contains(character) {
                fields.append((text: "", isQuoted: false))
            } else {
                fields[last].text.append(character)
            }
        }
        // A mark without its partner is just part of the text.
        guard isInside else { return fields }
        return line.replacingOccurrences(of: "\"", with: "").components(separatedBy: CharacterSet(charactersIn: ",;\t")).map { ($0, false) }
    }

    private static func server(in line: String) -> DNSServer? {
        let parts = fields(in: line)
            .flatMap { part -> [String] in
                // "Name = address" works too, but in a URL "=" is part of the address.
                guard !part.isQuoted, let equals = part.text.firstIndex(of: "="), !part.text[..<equals].contains("://") else { return [part.text] }
                return [String(part.text[..<equals]), String(part.text[part.text.index(after: equals)...])]
            }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        // "DoT" makes it a DoT server. In exported results it follows the address, which can be a host name.
        let dot = parts.lastIndex { $0.lowercased() == "dot" }.flatMap { $0 > 0 ? $0 : nil }
        let host = dot.map { parts[$0 - 1] }.flatMap { $0.contains(".") && !$0.contains("/") ? $0 : nil }
        let named = host.flatMap { host in server(at: "tls://\(host)").map { (address: host, server: $0) } }
        let first = parts.lazy.compactMap { part in server(at: part).map { (address: part, server: $0) } }.first
        guard var found = named ?? first else { return nil }
        if dot != nil, found.server.proto == .udp {
            found.server.proto = .dot
            if found.server.port == DNSProtocol.udp.defaultPort { found.server.port = DNSProtocol.dot.defaultPort }
        }
        // Not a number, such as the rank in exported results.
        let name = parts.indices.first { $0 != dot && parts[$0] != found.address && !parts[$0].allSatisfy(\.isNumber) }
        if let name { found.server.name = parts[name] }
        return found.server
    }

    /// The server at an address: an IP address, with or without a port, or one that starts with https:// or tls://.
    private static func server(at address: String) -> DNSServer? {
        let server: DNSServer
        if address.lowercased().hasPrefix("https://") {
            server = DNSServer(name: address, address: address, port: DNSProtocol.doh.defaultPort, proto: .doh)
        } else if address.lowercased().hasPrefix("tls://") {
            // tls://host or tls://host:port, the usual way to write a DoT server.
            guard let url = URL(string: address), let host = url.host, !host.isEmpty else { return nil }
            let port = url.port.flatMap { UInt16(exactly: $0) } ?? DNSProtocol.dot.defaultPort
            server = DNSServer(name: host, address: host, port: port, proto: .dot)
        } else if SocketAddress.isIPAddress(address) {
            server = DNSServer(name: address, address: address)
        } else {
            // 192.0.2.5:5353 or [2001:db8::5]:5353
            guard let colon = address.lastIndex(of: ":"), let port = UInt16(address[address.index(after: colon)...]), port > 0,
                  SocketAddress.isIPAddress(String(address[..<colon])) else { return nil }
            let host = address[..<colon].trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            server = DNSServer(name: address, address: host, port: port)
        }
        return server.hasUsableAddress ? server : nil
    }

    /// Reads website addresses from any text file. `skipped` has the lines without one.
    static func parseWebsites(_ data: Data) -> (domains: [String], skipped: [String]) {
        let text = text(from: data) ?? ""
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let skipped = lines.enumerated().filter { index, line in
            !line.hasPrefix("#") && !(index == 0 && isHeader(line)) && DomainParser.extract(from: line).valid.isEmpty
        }
        return (DomainParser.extract(from: text).valid, skipped.map(\.element))
    }

    /// The text in a file, which isn't always UTF-8: Windows apps and spreadsheets save other encodings too.
    static func text(from data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        var converted: NSString?
        let encoding = NSString.stringEncoding(for: data, encodingOptions: [.allowLossyKey: false], convertedString: &converted, usedLossyConversion: nil)
        return encoding == 0 ? nil : converted as String?
    }

    // MARK: Panels

    static func save(_ text: String, name: String, type: UTType) {
        save(Data(text.utf8), name: name, type: type)
    }

    static func save(_ data: Data, name: String, type: UTType) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = name
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try data.write(to: url, options: .atomic)
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    static func open(types: [UTType]) -> Data? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = types
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return nil }
        do {
            return try Data(contentsOf: url)
        } catch {
            NSAlert(error: error).runModal()
            return nil
        }
    }

    static func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: Helpers

    private static func number(_ value: Double) -> String {
        value.isFinite ? String(format: "%.2f", value) : ""
    }

    private static func csvField(_ text: String) -> String {
        guard text.contains(where: { $0 == "," || $0 == "\"" || $0 == "\n" }) else { return text }
        return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
    }
}

enum SystemLinks {
    @MainActor
    static func openNetworkSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") {
            NSWorkspace.shared.open(url)
        }
    }
}
