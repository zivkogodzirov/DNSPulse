import Testing
@testable import DNSPulse

/// Checked against published examples, not against DNS Pulse's own results.
@Suite("Statistics")
struct StatisticsTests {
    @Test("Welch's t-test")
    func welch() throws {
        let a = LatencyStats([27.5, 21.0, 19.0, 23.6, 17.0, 17.9, 16.9, 20.1, 21.9, 22.6, 23.1, 19.6, 19.0, 21.7, 21.4])
        let b = LatencyStats([27.1, 22.0, 20.8, 23.4, 23.4, 23.5, 25.8, 22.0, 24.8, 20.2, 21.9, 22.1, 22.9, 20.5, 24.4])
        let p = try #require(Statistics.welchPValue(a, b))
        #expect(abs(p - 0.0214) < 0.0001)
    }

    @Test("Paired t-test, on the sleep data that comes with R")
    func paired() throws {
        let p = try #require(Statistics.pairedPValue([1.2, 2.4, 1.3, 1.3, 0, 1.0, 1.8, 0.8, 4.6, 1.4]))
        #expect(abs(p - 0.002833) < 0.000001)
    }

    @Test("Fisher's exact test, on the lady tasting tea")
    func fisher() {
        #expect(abs(Statistics.fisherExactPValue(3, of: 4, 1, of: 4) - 34.0 / 70) < 0.0001)
        #expect(Statistics.fisherExactPValue(0, of: 500, 0, of: 500) == 1)
    }

    @Test("95% ranges use the right value of Student's t", arguments: [(1, 12.706), (10, 2.228), (60, 2.000), (1000, 1.962)])
    func studentsT(degreesOfFreedom: Int, value: Double) {
        #expect(abs(LatencyStats.tCritical95(degreesOfFreedom: degreesOfFreedom) - value) < 0.001)
    }
}
