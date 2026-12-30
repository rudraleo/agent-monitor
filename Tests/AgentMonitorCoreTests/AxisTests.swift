import Foundation
import Testing

@testable import AgentMonitorCore

@Suite struct AxisTests {
    @Test func topsAreRound() {
        #expect(Axis.top(0) == 1)
        #expect(Axis.top(17.2) == 20)
        #expect(Axis.top(20) == 20)
        #expect(abs(Axis.top(0.13) - 0.15) < 1e-9)
        #expect(Axis.top(3.4 * 1_073_741_824, binary: true) == 4 * 1_073_741_824)
        #expect(Axis.top(1000 * 1_048_576, binary: true) == 1000 * 1_048_576)
    }

    @Test func quietBucketsAreKeptAndDaysFollowTheClock() throws {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = try #require(TimeZone(identifier: "Europe/London"))
        let from = try #require(c.date(from: DateComponents(year: 2026, month: 10, day: 24, hour: 15)))
        let to = try #require(c.date(from: DateComponents(year: 2026, month: 10, day: 27, hour: 1)))
        let days = Axis.buckets(from: from, to: to, size: 86400, calendar: c)
        #expect(days.map { $0.duration / 3600 } == [24, 25, 24, 24])
        #expect(Axis.index(of: to, in: days) == 3)
        #expect(Axis.index(of: days[1].start, in: days) == 1)
        #expect(Axis.index(of: from.addingTimeInterval(-86400), in: days) == nil)
        let five = Axis.buckets(from: from.addingTimeInterval(61), to: from.addingTimeInterval(3661), size: 300, calendar: c)
        #expect(five.count == 13 && five[0].start == from)
    }

    @Test func samplesOverAllHistoryKeepTheirDetail() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try Store(url: dir.appendingPathComponent("t.sqlite"))
        for i in 0..<100 {
            try store.record(ts: .now.addingTimeInterval(Double(i - 100) * 600), values: ["all": (Double(i), 1, 1)])
        }
        #expect(try store.samples(key: "all", since: .distantPast).count == 100)
    }
}
