import Foundation
import Testing
@testable import ChuannongCore

@Test func storedUnifiedPasswordCannotBeReusedForAnotherStudent() throws {
    let original = SchoolCredential(account: "SYNTHETIC1", password: "local-only-test")
    let restored = try JSONDecoder().decode(SchoolCredential.self, from: JSONEncoder().encode(original))
    #expect(restored.belongs(to: "SYNTHETIC1"))
    #expect(!restored.belongs(to: "SYNTHETIC2"))
    #expect(!restored.belongs(to: nil))
    #expect(!SchoolCredential(account: "SYNTHETIC1", password: "").belongs(to: "SYNTHETIC1"))
}

@Test func unifiedLoginRequiresUserCompletedCurrentSchoolChallenge() throws {
    let challenge = try SchoolChallenge(response: .object(["code": .number(200), "id": .string("synthetic-challenge"), "data": .string("data:image/png;base64,dGVzdA==")]))
    let credential = SchoolCredential(account: "SYNTHETIC1", password: "test-secret")
    #expect(throws: SchoolFailure.verification) { try SchoolAuthentication.loginBody(credential: credential, code: " ", challenge: challenge) }
    let body = try #require(JSONSerialization.jsonObject(with: SchoolAuthentication.loginBody(credential: credential, code: "test-code", challenge: challenge)) as? [String: String])
    #expect(body == ["appid": "sicau-cas", "number": "SYNTHETIC1", "password": "test-secret", "code": "test-code", "uuid": "synthetic-challenge"])
    #expect(throws: SchoolFailure.structure) { try SchoolChallenge(response: .object(["code": .number(200), "id": .string("x"), "data": .string("https://foreign.invalid/challenge.png")])) }
}

@Test func expiredVPNAndCASContinueRecoveryButNetworkErrorsNeverTriggerLogin() {
    for failure in [SchoolFailure.vpn, .expired, .unifiedAuthentication] {
        #expect(SchoolAuthentication.canRecover(failure))
        #expect(SchoolAuthentication.requiresAuthentication(failure))
    }
    for error in [URLError(.notConnectedToInternet), URLError(.timedOut), URLError(.cancelled)] {
        #expect(!SchoolAuthentication.canRecover(error))
        #expect(!SchoolAuthentication.requiresAuthentication(error))
    }
    #expect(!SchoolAuthentication.canRecover(SchoolFailure.credentials))
    #expect(!SchoolAuthentication.canRecover(SchoolFailure.verification))
    #expect(!SchoolAuthentication.requiresAuthentication(SchoolFailure.changed))
    #expect(!SchoolAuthentication.requiresAuthentication(CancellationError()))
    #expect(!SchoolAuthentication.requiresAuthentication(SchoolFailure.structure))
    #expect(SchoolAuthentication.requiresAuthentication(SchoolFailure.verification))
    #expect(!SchoolBindingTimeout.permitsSessionRecovery(SchoolBindingTimeout.captcha))
    #expect(!SchoolBindingTimeout.permitsSessionRecovery(SchoolBindingTimeout.login))
}

@MainActor @Test func firstBindingReusesTheWebSessionOnlyAfterANativeSessionFailure() async throws {
    let url = URL(string: "https://webvpn.sicau.edu.cn/https/0123456789abcdef0123456789abcdef/")!
    let route = try #require(AcademicRoute(resourceURL: url))
    let identity = SchoolIdentity(studentID: "SYNTHETIC1", name: "测试同学", verifiedAt: .now)
    let failures: [SchoolFailure?] = [nil, .vpn, .expired, .unifiedAuthentication]
    for failure in failures {
        var attempts: [String] = []
        let binding = try await SchoolAuthentication.verifyBinding(firstBinding: true) {
            attempts.append("native")
            if let failure { throw failure }
            return (route, identity)
        } webRecovery: {
            attempts.append("web")
            return (route, identity)
        }
        let expected = failure == nil ? ["native"] : ["native", "web"]
        #expect(attempts == expected)
        #expect(binding.route == route && binding.identity == identity)
    }
}

@MainActor @Test func bindingDoesNotRepeatRecoveryOrRetryAnInteractiveFailure() async throws {
    let cases: [(firstBinding: Bool, failure: SchoolFailure, webAttempts: Int)] = [
        (true, .vpn, 1), (true, .verification, 0), (true, .credentials, 0),
        (true, .changed, 0), (false, .vpn, 0)
    ]
    for item in cases {
        var webAttempts = 0
        do {
            _ = try await SchoolAuthentication.verifyBinding(firstBinding: item.firstBinding) {
                throw item.failure
            } webRecovery: {
                webAttempts += 1
                throw SchoolFailure.unifiedAuthentication
            }
            Issue.record("Binding completed without a verified academic identity")
        } catch let error as SchoolFailure {
            let expected = item.webAttempts == 0 ? item.failure : SchoolFailure.unifiedAuthentication
            #expect(error == expected)
        }
        #expect(webAttempts == item.webAttempts)
    }
}

@MainActor @Test func cancelledBindingDoesNotStartWebRecovery() async throws {
    var webAttempts = 0
    let task = Task { @MainActor in
        try await SchoolAuthentication.verifyBinding(firstBinding: true) {
            throw SchoolFailure.vpn
        } webRecovery: {
            webAttempts += 1
            throw SchoolFailure.vpn
        }
    }
    task.cancel()
    do {
        _ = try await task.value
        Issue.record("Cancelled binding completed")
    } catch is CancellationError {}
    #expect(webAttempts == 0)
}

@MainActor @Test func firstBindingCanFinishAfterTheNativeVPNRequestTimesOut() async throws {
    let url = URL(string: "https://webvpn.sicau.edu.cn/https/0123456789abcdef0123456789abcdef/")!
    let route = try #require(AcademicRoute(resourceURL: url))
    let identity = SchoolIdentity(studentID: "SYNTHETIC1", name: "测试同学", verifiedAt: .now)
    var attempts: [String] = []
    let binding = try await SchoolAuthentication.verifyBinding(firstBinding: true) {
        attempts.append("native")
        throw NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
    } webRecovery: {
        attempts.append("web")
        return (route, identity)
    }
    #expect(attempts == ["native", "web"])
    #expect(binding.identity == identity && binding.route == route)
}

@MainActor @Test func bindingReportsTheLastTimedOutStepWithoutReplayingIt() async throws {
    var steps: [String] = []
    do {
        _ = try await SchoolAuthentication.verifyBinding(firstBinding: true) {
            steps.append("vpn")
            return try await SchoolBindingTimeout.vpn.run { throw URLError(.timedOut) }
        } webRecovery: {
            steps.append("portal")
            return try await SchoolBindingTimeout.portal.run { throw URLError(.timedOut) }
        }
        Issue.record("A timed-out portal completed binding")
    } catch let error as SchoolBindingTimeout {
        #expect(error == .portal)
    }
    #expect(steps == ["vpn", "portal"])
}

@MainActor @Test func offlineCancelledAndAlreadyBoundRequestsSkipBrowserRecovery() async throws {
    let cases: [(first: Bool, code: URLError.Code)] = [(true, .notConnectedToInternet), (true, .cancelled), (false, .timedOut)]
    for item in cases {
        var webAttempts = 0
        do {
            _ = try await SchoolAuthentication.verifyBinding(firstBinding: item.first) {
                throw URLError(item.code)
            } webRecovery: {
                webAttempts += 1
                throw SchoolFailure.vpn
            }
            Issue.record("A failed request completed binding")
        } catch let error as URLError {
            #expect(error.code == item.code)
        }
        #expect(webAttempts == 0)
    }
}

@Test func portalConfirmationBelongsOnlyToTheCurrentAttempt() {
    var attempt = SchoolPortalAttempt(account: " SYNTHETIC1 ")
    #expect(!attempt.confirmed)
    attempt.confirmed = true
    #expect(attempt.expectedOwner == "SYNTHETIC1")
    let next = SchoolPortalAttempt(account: "  ")
    #expect(!next.confirmed)
    #expect(next.expectedOwner == nil)
}

@Test func blankAuthenticationPageDoesNotDisableTheTimeout() {
    var page = SchoolDocument(url: SchoolServiceNavigation.unified.absoluteString, text: "  ")
    #expect(!SchoolPortalAttempt.awaitingInput(page))
    page.challengeRequired = true
    #expect(SchoolPortalAttempt.awaitingInput(page))
    page.challengeRequired = false
    page.authenticationRequired = true
    #expect(SchoolPortalAttempt.awaitingInput(page))
}
