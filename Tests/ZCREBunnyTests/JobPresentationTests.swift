import XCTest
@testable import ZCREBunny
import ZCRECore

final class JobPresentationTests: XCTestCase {
    private func job(_ status: JobStatus) -> GenerationJob {
        GenerationJob(id: "job", model: "gpt-image-2", mediaType: "image", status: status, createdAt: .now)
    }

    func testOnlySucceededJobsOpenResults() {
        for status in [JobStatus.queued, .running, .failed, .cancelled, .unknown] {
            XCTAssertEqual(JobPresentation.destination(for: job(status), demo: false, workspace: "account"), .detail)
        }
        XCTAssertEqual(JobPresentation.destination(for: job(.succeeded), demo: false, workspace: "account"), .result)
    }

    func testDemoResultRequiresDemoWorkspace() {
        XCTAssertEqual(JobPresentation.destination(for: job(.succeeded), demo: true, workspace: "demo"), .demoResult)
        XCTAssertEqual(JobPresentation.destination(for: job(.succeeded), demo: true, workspace: "account"), .result)
    }
}
