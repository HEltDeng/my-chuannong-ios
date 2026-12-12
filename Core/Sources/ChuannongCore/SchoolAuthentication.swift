import Foundation

/// Passwords are encoded only for the device-only school Keychain and school HTTPS request.
public struct SchoolCredential: Codable, Sendable {
    public let account: String
    public let password: String
    public init(account: String, password: String) { self.account = account; self.password = password }
    public func belongs(to owner: String?) -> Bool { owner == account && SchoolSSOEnvelope.validOwner(account) && !password.isEmpty }
}

public struct SchoolChallenge: Sendable {
    public let id: String
    public let image: Data
    public init(response: JSONValue) throws {
        let encoded = response["data"].text
        guard response["code"].number == 200, !response["id"].text.isEmpty,
              let comma = encoded.firstIndex(of: ","),
              ["data:image/png;base64", "data:image/jpeg;base64", "data:image/gif;base64"].contains(String(encoded[..<comma])),
              let bytes = Data(base64Encoded: String(encoded[encoded.index(after: comma)...])),
              !bytes.isEmpty, bytes.count < 1_000_000 else { throw SchoolFailure.structure }
        id = response["id"].text; image = bytes
    }
}

struct SchoolPortalAttempt {
    let expectedOwner: String?
    var confirmed = false

    init(account: String = "") {
        let trimmed = account.trimmingCharacters(in: .whitespacesAndNewlines)
        expectedOwner = trimmed.isEmpty ? nil : trimmed
    }

    static func awaitingInput(_ page: SchoolDocument) -> Bool {
        page.authenticationRequired || page.challengeRequired == true ||
            page.hasAuthenticationControls == true
    }
}

enum SchoolBindingTimeout: String, LocalizedError {
    case captcha = "获取川农 e 验证码超时，请点验证码刷新。"
    case login = "川农 e 登录请求超时，尚未确认登录结果。请重新输入验证码，或打开学校认证页面。"
    case vpn = "连接校园 VPN 超时，请检查网络后重试。"
    case portal = "加载校园 VPN 门户超时，请检查网络后重试。"
    case academic = "教务统一认证超时，请稍后重试。"
    case identity = "读取教务学籍超时，尚未完成学号核对。请稍后重试。"

    var errorDescription: String? { rawValue }

    static func isURLTimeout(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorTimedOut
    }

    static func permitsSessionRecovery(_ error: Error) -> Bool {
        if let step = error as? Self { return step != .captcha && step != .login }
        return isURLTimeout(error)
    }

    @MainActor func run<Value>(_ operation: @MainActor () async throws -> Value) async throws -> Value {
        do { return try await operation() }
        catch where Self.isURLTimeout(error) {
            try Task.checkCancellation()
            throw self
        }
    }
}

public enum SchoolAuthentication {
    typealias VerifiedBinding = (route: AcademicRoute, identity: SchoolIdentity)

    /// Both attempts use a session that CAS has already authenticated.
    @MainActor static func verifyBinding(
        firstBinding: Bool,
        native: @MainActor () async throws -> VerifiedBinding,
        webRecovery: @MainActor () async throws -> VerifiedBinding
    ) async throws -> VerifiedBinding {
        do { return try await native() }
        catch where firstBinding && (canRecover(error) || SchoolBindingTimeout.permitsSessionRecovery(error)) {
            try Task.checkCancellation()
            return try await webRecovery()
        }
    }

    public static func loginBody(credential: SchoolCredential, code: String, challenge: SchoolChallenge) throws -> Data {
        guard SchoolSSOEnvelope.validOwner(credential.account), !credential.password.isEmpty,
              !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw SchoolFailure.verification }
        return try JSONSerialization.data(withJSONObject: ["appid": "sicau-cas", "number": credential.account,
            "password": credential.password, "code": code, "uuid": challenge.id])
    }
    public static func requiresAuthentication(_ error: Error) -> Bool {
        guard let reason = SchoolFailure.reason(error) else { return false }
        return [.expired, .vpn, .unifiedAuthentication, .verification, .credentials, .autoLoginDisabled, .autoLoginStopped].contains(reason)
    }
    public static func canRecover(_ error: Error) -> Bool {
        guard let reason = SchoolFailure.reason(error) else { return false }
        return [.expired, .vpn, .unifiedAuthentication].contains(reason)
    }
}
