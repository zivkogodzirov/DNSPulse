import SwiftUI

/// Plain-English advice worked out from one finished run.
struct Recommendation {
    struct Point: Identifiable {
        let id: String
        let icon: String
        let tint: Color
        let text: String
        var isEstimate = false
    }

    let main: ServerResult
    /// From a different provider. When the winner is the current DNS: the best alternative instead.
    let backup: ServerResult?
    /// `main` is the DNS the Mac already uses.
    let keepCurrent: Bool
    /// Whether switching to `main` makes sense (see `BenchmarkRun.makesPlainPointless(for:)`).
    let isAdvised: Bool
    /// Servers this test can't tell apart from `main`, best first.
    let tied: [ServerResult]
    /// The fastest encrypted server, offered when plain DNS is intercepted and the Mac doesn't use encrypted DNS yet.
    let encryptedAlternative: ServerResult?
    let points: [Point]

    /// The ranking to advise by. Server distance leaves out how long the lookups take, so on its own it could recommend
    /// a slow DNS.
    static func basis(for metric: RankingMetric) -> RankingMetric {
        metric == .serverDistance ? .lookupAndConnection : metric
    }

    init?(run: BenchmarkRun, metric: RankingMetric, current: CurrentDNS) {
        let ranked = run.ranked(by: metric)
        guard let best = ranked.first(where: { $0.successes > 0 }) else { return nil }
        let isPlainPointless = run.makesPlainPointless(for: current)
        let choices = isPlainPointless ? ranked.filter(\.proto.isEncrypted) : ranked
        let winner = choices.first { $0.successes > 0 } ?? best
        let isPlainSkipped = winner.id != best.id
        main = winner
        isAdvised = !isPlainPointless || winner.proto.isEncrypted
        let tied = isPlainPointless
            ? choices.filter { $0.successes > 0 && $0.value(for: metric).isFinite && !$0.isSameServer(as: winner) && run.isTied(winner, $0, by: metric) == true }
            : run.tiedWithWinner(by: metric)
        self.tied = tied
        let using = Set(current.results(in: run).map(\.id))
        let mine = current.result(in: run, by: metric)
        keepCurrent = using.contains(winner.id)
        if keepCurrent {
            backup = choices.first { $0.successes > 0 && $0.value(for: metric).isFinite && !using.contains($0.id) }
        } else {
            backup = isAdvised ? run.backup(for: winner, metric: metric) : nil
        }
        let intercepted = run.interceptionDetected == true && winner.proto == .udp
        encryptedAlternative = intercepted && current.encrypted == nil ? ranked.first { $0.proto.isEncrypted && $0.successes > 0 && $0.value(for: metric).isFinite } : nil

        var points: [Point] = []
        if run.status == .cancelled {
            points.append(Point(id: "stopped", icon: "pause.circle.fill", tint: .orange,
                                text: "This test was stopped early, so treat these suggestions as a rough guide."))
        }
        if keepCurrent {
            let encrypted = current.encrypted.map { " Your Mac uses it for everything, encrypted (“\(Self.md($0.name))” in System Settings)." } ?? ""
            let why = isPlainSkipped ? "It was the best encrypted DNS in this test" : "It did best in this test"
            points.append(Point(id: "keep", icon: "checkmark.seal.fill", tint: .green,
                                text: "**Keep your current DNS.** \(why), so there's nothing to change.\(encrypted)"))
        } else if winner.isSystem, let encrypted = current.encrypted {
            let goBack = intercepted ? "" : " Removing that in System Settings would go back to it, without encryption."
            points.append(Point(id: "network", icon: "wifi.router.fill", tint: .blue,
                                text: "**The DNS in your network settings did best**, usually your router's, but your Mac doesn't use it: it uses **\(Self.md(encrypted.name))**.\(goBack)"))
        } else if winner.isSystem {
            points.append(Point(id: "network", icon: "wifi.router.fill", tint: .blue,
                                text: "**The DNS your Mac used during this test did best** (\(Self.md(winner.address))), but it uses **\(Self.md(current.label))** now. You can change that in System Settings → Network."))
        } else if let backup {
            let why = winner.proto.isEncrypted
                ? "If \(Self.md(winner.name)) ever has problems, **\(Self.md(backup.name))** is the next best encrypted option from another provider."
                : "Use **\(Self.md(backup.name))** (\(backup.address)) as the backup: it's from a different provider, so one outage won't stop your lookups."
            points.append(Point(id: "backup", icon: "square.stack.3d.up.fill", tint: .blue, text: why))
        }
        if isPlainSkipped {
            points.append(Point(id: "skipped", icon: "exclamationmark.shield.fill", tint: .orange,
                                text: "**\(Self.md(best.name)) did better, but it's plain DNS**, which this network intercepts: your router or ISP answers it, unencrypted, whichever server you pick. Your Mac gets around that with encrypted DNS, so only encrypted servers are suggested here."))
        }
        if !tied.isEmpty, isAdvised {
            let names = Self.md(TieText.names([winner] + tied))
            let advice = tied.allSatisfy { $0.providerKey == winner.providerKey }
                ? "They're from the same provider. Some addresses also block malware or adult websites: if one of these does, choose by that. Otherwise it doesn't matter which you use."
                : "Choose between them on privacy policy or filtering (such as malware or ad blocking) rather than speed, or re-test them with more rounds."
            points.append(Point(id: "tie", icon: "equal.circle.fill", tint: .indigo,
                                text: "**\(names) are statistically tied**: the differences are within measurement noise. \(advice)"))
        }
        points += Self.destinationPoints(run: run, ranked: ranked, winner: winner, current: keepCurrent ? nil : mine, metric: metric, tied: tied)
        if let encrypted = current.encrypted, winner.proto == .udp, !winner.isSystem, isAdvised {
            points.append(Point(id: "encrypted", icon: "lock.open.fill", tint: .orange,
                                text: "**Your Mac uses encrypted DNS now** (“\(Self.md(encrypted.name))”), and that goes before a plain DNS like this one. To switch, you'd have to remove it in System Settings, and your lookups would no longer be encrypted."))
        }
        if !keepCurrent, winner.proto == .dot {
            points.append(Point(id: "dot", icon: "lock.fill", tint: .teal,
                                text: "**\(Self.md(winner.name)) is encrypted DNS (DNS-over-TLS).** macOS network settings only take plain DNS addresses and browsers only offer DoH, so install it as an encrypted DNS profile for the whole Mac."))
        } else if !keepCurrent, winner.proto == .doh {
            points.append(Point(id: "doh", icon: "lock.fill", tint: .purple,
                                text: "**\(Self.md(winner.name)) is encrypted DNS (DNS-over-HTTPS).** macOS network settings only take IP addresses, so turn it on in your browser's *Secure DNS* setting, or install it as an encrypted DNS profile for the whole Mac."))
        }
        for server in [winner, backup].compactMap({ $0 }) where server.successRate < 0.99 && server.attempts > 0 {
            let advice = server.id == winner.id
                ? "Each failed lookup can stall a page for seconds. Keep a backup set and test again later to see whether it was a blip."
                : "A backup is only used when the main server fails, but a more reliable one would be safer."
            points.append(Point(id: "reliability-\(server.id)", icon: "exclamationmark.triangle.fill", tint: .orange,
                                text: "**\(Self.md(server.name)) answered only \(Format.percent(server.successRate)) of lookups.** \(advice)"))
        }
        if intercepted {
            let way: String
            if let encrypted = current.encrypted {
                way = "Your Mac already gets around it with encrypted DNS (**\(Self.md(mine?.name ?? encrypted.host))**), so keep that."
            } else if let encryptedAlternative {
                way = "Encrypted DNS gets around it: **\(Self.md(encryptedAlternative.name))** was the fastest encrypted server here at \(Format.ms(encryptedAlternative.value(for: metric)))."
            } else {
                way = "Encrypted DNS gets around it: switch on the DoT and DoH servers and test again to find the fastest one."
            }
            points.append(Point(id: "intercepted", icon: "exclamationmark.shield.fill", tint: .orange,
                                text: "**Plain DNS is intercepted on this network**, so the UDP times mostly measure your router or ISP, and switching servers may change nothing. \(way)"))
        }
        if !keepCurrent, let mine, tied.contains(where: { $0.isSameServer(as: mine) }) {
            points.append(Point(id: "saving", icon: "gauge.with.dots.needle.33percent", tint: .secondary,
                                text: "Your current DNS (\(Self.md(mine.nameAsCurrent))) is statistically tied with \(Self.md(winner.name)), so switching wouldn't make a noticeable speed difference."))
        } else if !keepCurrent, !intercepted, !metric.needsConnections,
                  let saving = Self.saving(main: winner, current: mine, dns: current, hasOldDNS: run.systemResult != nil, metric: metric) {
            points.append(saving)
        }
        self.points = points
    }

    /// Once the test's destinations are checked: whether the winner sends you to near servers, and what it saves per new
    /// website against your current DNS (nil when that is the winner) once the distance is counted too.
    private static func destinationPoints(run: BenchmarkRun, ranked: [ServerResult], winner: ServerResult, current: ServerResult?,
                                          metric: RankingMetric, tied: [ServerResult]) -> [Point] {
        let destinations = run.destinations
        guard destinations.isChecked, let its = destinations.summaries[winner.id], its.websites > 0 else { return [] }
        var points: [Point] = []
        if destinations.sendsFartherThanOthers(winner.id), let nearest = destinations.nearestOnAverage(among: ranked),
           let theirs = destinations.summaries[nearest.id] {
            points.append(Point(id: "destinations", icon: "location.north.line.fill", tint: .orange,
                                text: "**\(md(winner.name)) sends you to farther servers than the others:** farther on \(its.farther) of \(Format.count(its.websites, "website")), about \(Format.ms(its.averageExtra - theirs.averageExtra)) more per connection than **\(md(nearest.name))**, whose picks are nearest."))
        } else {
            points.append(Point(id: "destinations", icon: "location.north.line.fill", tint: .teal,
                                text: "**\(md(winner.name)) also sends you to near servers:** the nearest on \(its.nearest) of \(Format.count(its.websites, "website"))."))
        }

        // When your current DNS is tied with the winner, the advice already says switching makes no real difference.
        guard metric.needsConnections, let current, current.successes > 0, !tied.contains(where: { $0.isSameServer(as: current) }),
              let now = destinations.summaries[current.id] else { return points }
        // The lookup part the connection-based ranking uses (see `ServerResult.value(for:)`).
        let lookup = current.score - winner.score
        let distance = DestinationReport.tripsPerNewWebsite * (now.averageExtra - its.averageExtra)
        guard lookup.isFinite, distance.isFinite else { return points }
        func part(_ value: Double, _ what: String) -> String {
            abs(value) < 0.5 ? "about the same \(what)" : "\(Format.ms(abs(value))) \(value > 0 ? "saved" : "lost") \(what)"
        }
        let total = lookup + distance
        let headline = abs(total) < 1
            ? "**Per new website, about the same as your current DNS**"
            : "**Per new website, about \(Format.ms(abs(total))) \(total > 0 ? "faster" : "slower") than your current DNS**"
        points.append(Point(id: "per-website", icon: "stopwatch", tint: total >= 0 ? .green : .orange,
                            text: "\(headline) (\(md(current.nameAsCurrent))): \(part(lookup, "on the lookup")) and \(part(distance, "on the way to the server")).",
                            isEstimate: true))
        return points
    }

    /// Server names go into Markdown, so characters that would start formatting are escaped.
    private static func md(_ text: String) -> String {
        var escaped = ""
        for character in text {
            if "*_`[]\\".contains(character) { escaped.append("\\") }
            escaped.append(character)
        }
        return escaped
    }

    /// "About N ms faster per lookup" against the DNS the Mac uses now, clearly an estimate. `hasOldDNS`: the test did
    /// include Current System DNS, but that was another one then.
    private static func saving(main: ServerResult, current: ServerResult?, dns: CurrentDNS, hasOldDNS: Bool, metric: RankingMetric) -> Point? {
        guard let current else {
            let text: String
            if let encrypted = dns.encrypted {
                text = "Include the DNS your Mac uses now (**\(md(encrypted.host))**) in your next test to see how much faster this would be than what you use now."
            } else if hasOldDNS {
                text = "Your Mac uses another DNS now (**\(md(dns.label))**) than during this test. Run a new test to see how much faster this would be."
            } else {
                text = "Include **Current System DNS** in your next test to see how much faster this would be than what you use now."
            }
            return Point(id: "saving", icon: "gauge.with.dots.needle.67percent", tint: .secondary, text: text)
        }
        guard current.successes > 0 else { return nil }
        // Typical-lookup metrics compare directly; for best-case or worst-case rankings, compare averages.
        let basis: RankingMetric = [.score, .average, .median].contains(metric) ? metric : .average
        let difference = current.value(for: basis) - main.value(for: basis)
        guard difference.isFinite, difference > 0 else { return nil }
        let name = md(current.nameAsCurrent)
        let text: String
        if difference < 1 {
            text = "About the same speed as your current DNS (\(name)): less than 1 ms per lookup."
        } else {
            let perLookup = difference < 10 ? String(format: "%.1f", difference) : "\(Int(difference.rounded()))"
            text = "About \(perLookup) ms faster per lookup than your current DNS (\(name)). Opening a new website typically needs 10–20 lookups, so roughly \(range(difference * 10, difference * 20)) quicker on first visits."
        }
        return Point(id: "saving", icon: "gauge.with.dots.needle.67percent", tint: .green, text: text, isEstimate: true)
    }

    /// Rounded so the estimate doesn't look more precise than it is: 194 → 190 ms, 2,340 → 2.3 s.
    private static func range(_ low: Double, _ high: Double) -> String {
        func seconds(_ value: Double) -> String { String(format: "%.1f", value / 1000) }
        func ms(_ value: Double) -> Int { value < 100 ? Int(value.rounded()) : Int((value / 10).rounded()) * 10 }
        if low >= 1000 { return "\(seconds(low))–\(seconds(high)) s" }
        if high >= 1000 { return "\(ms(low)) ms – \(seconds(high)) s" }
        return "\(ms(low))–\(ms(high)) ms"
    }
}

/// "What you should do": the advice above as a compact card, with buttons to act on it.
struct RecommendationPanel: View {
    let run: BenchmarkRun
    let metric: RankingMetric

    @EnvironmentObject private var store: AppStore
    @ObservedObject private var actions = DNSActionCenter.shared
    @ObservedObject private var dns = CurrentDNSMonitor.shared
    @Environment(\.accent) private var accent

    private var basis: RankingMetric { Recommendation.basis(for: metric) }

    var body: some View {
        if let advice = Recommendation(run: run, metric: basis, current: dns.current) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 10) {
                    Image(systemName: "lightbulb.max.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: 30, height: 30)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.yellow.gradient))
                    VStack(alignment: .leading, spacing: 1) {
                        Text("What you should do").font(.headline)
                        if basis != metric {
                            Text("Based on \(basis.title), as \(metric.title) leaves out how long the lookups take.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer()
                }

                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 12) { picks(advice) }
                        .frame(minWidth: 560, idealWidth: 560, maxWidth: .infinity)
                    VStack(spacing: 10) { picks(advice) }
                }
                .fixedSize(horizontal: false, vertical: true)

                if !advice.points.isEmpty {
                    VStack(alignment: .leading, spacing: 9) {
                        ForEach(advice.points) { point in
                            AdviceRow(point: point)
                        }
                    }
                }

                buttons(advice)
            }
            .card(padding: 18)
        }
    }

    @ViewBuilder
    private func picks(_ advice: Recommendation) -> some View {
        PickTile(role: advice.keepCurrent ? "KEEP USING" : advice.isAdvised ? "MAIN DNS" : "BEST IN THIS TEST", result: advice.main, metric: basis, isMain: true)
        if let backup = advice.backup {
            PickTile(role: advice.keepCurrent ? "NEXT BEST" : "BACKUP DNS", result: backup, metric: basis, isMain: false)
        } else {
            Text(advice.isAdvised ? "No backup: no other provider with the same kind of DNS worked in this test."
                 : "No encrypted DNS answered in this test. Switch on the DoT and DoH servers to compare yours with others.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, minHeight: 58, maxHeight: .infinity, alignment: .leading)
                .padding(.horizontal, 12)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.1), style: StrokeStyle(lineWidth: 1, dash: [4, 3])))
        }
    }

    @ViewBuilder
    private func buttons(_ advice: Recommendation) -> some View {
        let main = advice.main
        let encryptedOff = store.servers.contains { $0.proto.isEncrypted && !$0.isEnabled }
        FlowLayout(spacing: 10) {
            if advice.keepCurrent || !advice.isAdvised {
                // Nothing to change.
            } else if main.canBeSystemDNS {
                Button { actions.proposeSwitch(to: main, in: run, metric: basis) } label: {
                    Label("Use \(main.name)…", systemImage: "checkmark.circle.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(actions.isWorking)
            } else if main.proto.isEncrypted {
                Button { actions.saveProfile(for: main) } label: {
                    Label("Install as Encrypted DNS Profile…", systemImage: "lock.shield.fill")
                }
                .buttonStyle(.borderedProminent)
            }
            if let encrypted = advice.encryptedAlternative {
                Button { actions.saveProfile(for: encrypted) } label: {
                    Label("Install \(encrypted.name) Profile…", systemImage: "lock.shield")
                }
            } else if run.interceptionDetected == true, main.proto == .udp, encryptedOff {
                Button("Switch On Encrypted Servers") { store.enableEncryptedServers() }
            }
            if !advice.tied.isEmpty {
                RetestButton(run: run, contenders: [main] + advice.tied)
            }
            if actions.canRestore {
                Button { Task { await actions.proposeRestore() } } label: {
                    Label("Restore Previous DNS", systemImage: "arrow.uturn.backward")
                }
                .disabled(actions.isWorking)
            }
        }
        .controlSize(.regular)
    }
}

private struct PickTile: View {
    let role: String
    let result: ServerResult
    let metric: RankingMetric
    let isMain: Bool

    @Environment(\.accent) private var accent

    var body: some View {
        HStack(spacing: 10) {
            ServerAvatar(name: result.avatarName, color: result.color, isSystem: result.isSystem, size: 34)
            VStack(alignment: .leading, spacing: 2) {
                Text(role)
                    .font(.system(size: 10, weight: .semibold))
                    .tracking(0.6)
                    .foregroundStyle(isMain ? accent : .secondary)
                HStack(spacing: 6) {
                    Text(result.name).font(.headline).lineLimit(1)
                    ProtocolBadge(proto: result.proto)
                }
                let time = "\(Format.ms(result.value(for: metric))) \(metric.shortTitle)"
                let answered = "\(Format.percent(result.successRate)) answered"
                ViewThatFits(in: .horizontal) {
                    Text("\(result.shortAddress) · \(time) · \(answered)")
                    VStack(alignment: .leading, spacing: 1) {
                        Text(result.shortAddress)
                        Text("\(time) · \(answered)")
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(result.shortAddress).truncationMode(.middle)
                        Text(time)
                        Text(answered)
                    }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(isMain ? accent.opacity(0.08) : Color.primary.opacity(0.04)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(isMain ? accent.opacity(0.3) : Color.primary.opacity(0.08)))
    }
}

private struct AdviceRow: View {
    let point: Recommendation.Point

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Image(systemName: point.icon)
                .foregroundStyle(point.tint)
                .frame(width: 18)
            VStack(alignment: .leading, spacing: 3) {
                if point.isEstimate {
                    TagLabel(text: "ESTIMATE", color: .green)
                }
                Text(.init(point.text))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .font(.callout)
    }
}
