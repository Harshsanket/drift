import Testing
@testable import Drift
@Test func liveRepeatedSpeedSamples() async throws {
    let result = try await SpeedTest.run()
    #expect(result.downloadMbps > 0 && result.downloadMbps.isFinite)
    #expect(result.uploadMbps > 0 && result.uploadMbps.isFinite)
}
