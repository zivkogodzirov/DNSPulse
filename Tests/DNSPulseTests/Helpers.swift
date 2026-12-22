import Foundation
@testable import DNSPulse

// What the tests share: made-up test results, and DNS servers that run on this Mac, so nothing needs the internet.

/// The same "random" numbers every time, so a test can't pass on one Mac and fail on another.
struct FixedRandom: RandomNumberGenerator {
    private var state: UInt64 = 1

    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state ^ (state >> 32)
    }
}

/// A server in a made-up test: how long its answers take, give or take 5 ms, and how many of its lookups get none.
struct Racer {
    let name: String
    let ms: Double
    let lost: Int

    init(_ name: String, _ ms: Double, lost: Int = 0) {
        self.name = name
        self.ms = ms
        self.lost = lost
    }
}

extension BenchmarkRun {
    /// A finished test of 100 websites in 5 rounds, so 500 lookups on each server. The first server's answers all point
    /// to 198.51.100.1, the second's to 198.51.100.2 and so on.
    static func made(_ racers: Racer...) -> BenchmarkRun {
        var random = FixedRandom()
        var run = BenchmarkRun(rounds: 5, mode: .realWorld, recordType: .a, timeoutMs: 2000, domains: (1...100).map { "site\($0).example" })
        for (index, racer) in racers.enumerated() {
            let server = DNSServer(name: racer.name, address: "192.0.2.\(index + 1)")
            run.add(ServerResult(server: server, address: server.address, timeoutMs: run.timeoutMs))
            var lost = racer.lost
            for round in 1...run.rounds {
                for domain in run.domains {
                    let ms = racer.ms + Double.random(in: -5...5, using: &random)
                    let result: ProbeResult = lost > 0 ? .failure(.timeout) : .answered(rcode: 0, latencyMs: ms)
                    lost -= 1
                    run.record(BenchmarkSample(serverID: server.id, round: round, domain: domain, result: result,
                                               addresses: ["198.51.100.\(index + 1)"]), at: index)
                }
            }
        }
        run.status = .completed
        return run
    }
}

/// A DNS server on this Mac that answers every question with the address 192.0.2.1.
final class LocalDNSServer: @unchecked Sendable {
    let name: String
    let port: UInt16
    private let queue = DispatchQueue(label: "local DNS server")
    private let source: DispatchSourceRead
    private var isSilent: Bool

    /// Answers after `delay` seconds, or not at all while it `isSilent`.
    init(_ name: String, delay: TimeInterval = 0, isSilent: Bool = false) throws {
        self.name = name
        self.isSilent = isSilent
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let isBound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                // Port 0 lets macOS pick a free one, which getsockname tells.
                bind(descriptor, $0, length) == 0 && getsockname(descriptor, $0, &length) == 0
            }
        }
        guard isBound else { throw POSIXError(.EADDRINUSE) }
        port = UInt16(bigEndian: address.sin_port)
        source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
        source.setCancelHandler { close(descriptor) }
        source.setEventHandler { [weak self] in self?.answer(on: descriptor, after: delay) }
        source.activate()
    }

    deinit { source.cancel() }

    func setSilent(_ silent: Bool) {
        queue.sync { isSilent = silent }
    }

    private func answer(on descriptor: Int32, after delay: TimeInterval) {
        var question = [UInt8](repeating: 0, count: 512)
        var sender = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let count = withUnsafeMutablePointer(to: &sender) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(descriptor, &question, question.count, 0, $0, &length) }
        }
        guard count > 12, !isSilent else { return }
        let answer = Self.answer(to: Array(question[..<count]))
        queue.asyncAfter(deadline: .now() + delay) { [weak self] in
            // Without the server, its socket is closed.
            guard self != nil else { return }
            _ = withUnsafePointer(to: &sender) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(descriptor, answer, answer.count, 0, $0, length) }
            }
        }
    }

    private static func answer(to question: [UInt8]) -> [UInt8] {
        var end = 12
        while question[end] != 0 { end += Int(question[end]) + 1 }
        end += 5 // the last zero, then the type and the class
        var answer = Array(question[..<end])
        answer[2] = 0x81 // an answer
        answer[7] = 1 // with one record
        answer[11] = 0 // and nothing after it
        return answer + [0xC0, 12, 0, 1, 0, 1, 0, 0, 0, 60, 0, 4, 192, 0, 2, 1]
    }
}
