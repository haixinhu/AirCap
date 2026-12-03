import CoreFoundationKit
import Testing

@Test
func perfMetricsRecordsAndResetsStats() {
    PerfMetrics.reset()
    #expect(PerfMetrics.stat(for: "test.op") == nil)

    PerfMetrics.record("test.op", elapsed: .milliseconds(10))
    PerfMetrics.record("test.op", elapsed: .milliseconds(20))

    let stat = PerfMetrics.stat(for: "test.op")
    #expect(stat?.count == 2)
    #expect(abs((stat?.lastMs ?? 0) - 20.0) < 0.01)
    #expect(abs((stat?.maxMs ?? 0) - 20.0) < 0.01)
    #expect(abs((stat?.avgMs ?? 0) - 15.0) < 0.01)

    let value = PerfMetrics.measure("test.sync") { 42 }
    #expect(value == 42)
    #expect(PerfMetrics.stat(for: "test.sync")?.count == 1)
    #expect(PerfMetrics.snapshot().count == 2)

    PerfMetrics.reset()
    #expect(PerfMetrics.snapshot().isEmpty)
}
