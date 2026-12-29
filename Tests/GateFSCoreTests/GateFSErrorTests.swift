import Foundation
import Testing
@testable import GateFSContracts

struct ErrorCase: Sendable {
    let error: GateFSError
    let exitCode: Int32
    let code: String
}

private let revision = Revision(changeID: UUID(), generation: 1, manifestDigest: "abc")

@Test(arguments: [
    ErrorCase(error: .invalidArgument("bad"), exitCode: 2, code: "invalid-argument"),
    ErrorCase(error: .unsupported("symlink"), exitCode: 2, code: "unsupported"),
    ErrorCase(error: .serviceUnavailable("down"), exitCode: 3, code: "service-unavailable"),
    ErrorCase(error: .unauthorized("denied"), exitCode: 4, code: "unauthorized"),
    ErrorCase(error: .revisionConflict(revision), exitCode: 5, code: "revision-conflict"),
    ErrorCase(error: .storageFailure("disk"), exitCode: 6, code: "storage-failure"),
    ErrorCase(error: .ioFailure("read"), exitCode: 6, code: "io-failure"),
    ErrorCase(error: .busy("reconciling"), exitCode: 6, code: "busy"),
    ErrorCase(error: .timedOut("deadline"), exitCode: 7, code: "timed-out"),
])
func errorCaseExitCodeAndCodeMatch(errorCase: ErrorCase) {
    #expect(errorCase.error.exitCode == errorCase.exitCode)
    #expect(errorCase.error.code == errorCase.code)
}

@Test func revisionConflictExitsWithFive() {
    let error = GateFSError.revisionConflict(revision)
    #expect(error.exitCode == 5)
    #expect(error.code == "revision-conflict")
}
