import Foundation
import SwiftUI

/// A full-screen, top-aligned login. Refresh owns the continuation, so authentication
/// never sends the student to settings or requires a second press of Refresh.
struct SchoolAuthenticationView: View {
    var resume: SchoolAuthenticationRequest?
    @Environment(SchoolSession.self) private var school
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var account = ""
    @State private var password = ""
    @State private var code = ""
    @State private var challenge: SchoolChallenge?
    @State private var saved = false
    @State private var loading = false
    @State private var submitting = false
    @State private var error: String?
    @State private var task: Task<Void, Never>?
    @State private var official = false
    @State private var officialAttempt = SchoolPortalAttempt()
    @State private var initialized = false
    #if DEBUG
    @State private var officialDiagnosticStart: Date?
    #endif
    @FocusState private var field: Field?
    private enum Field { case account, password, code }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                if submitting {
                    ProgressView("正在登录并刷新…").frame(maxWidth: .infinity).padding(.top, 32)
                } else {
                    if !saved {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("学号").font(.subheadline.weight(.medium))
                            TextField("", text: $account, prompt: Text("请输入学号").foregroundStyle(Color(uiColor: .label)))
                                .textContentType(.username).textInputAutocapitalization(.never).autocorrectionDisabled()
                                .focused($field, equals: .account).submitLabel(.next).onSubmit { field = .password }
                                .accessibilityIdentifier("school-account").authInput()
                        }
                        VStack(alignment: .leading, spacing: 10) {
                            Text("密码").font(.subheadline.weight(.medium))
                            SecureField("", text: $password, prompt: Text("请输入川农 e 密码").foregroundStyle(Color(uiColor: .label)))
                                .textContentType(.password).focused($field, equals: .password)
                                .submitLabel(.next).onSubmit { field = .code }
                                .accessibilityIdentifier("school-password").authInput()
                        }
                    }
                    VStack(alignment: .leading, spacing: 10) {
                        Text("验证码").font(.subheadline.weight(.medium))
                        HStack(spacing: 12) {
                            TextField("", text: $code, prompt: Text("请输入验证码").foregroundStyle(Color(uiColor: .label)))
                                .textInputAutocapitalization(.never).autocorrectionDisabled()
                                .focused($field, equals: .code).submitLabel(.go).onSubmit { submit() }
                                .accessibilityIdentifier("school-verification-code").authInput()
                            Button { reloadChallenge() } label: {
                                if let challenge, let image = UIImage(data: challenge.image) {
                                    Image(uiImage: image).resizable().scaledToFit().frame(width: 120, height: 48)
                                } else if loading {
                                    ProgressView().frame(width: 120, height: 48)
                                } else {
                                    Text("重试验证码").frame(width: 120, height: 48)
                                }
                            }.disabled(loading).accessibilityLabel("更换验证码")
                        }
                    }
                    if let error { Text(error).font(.subheadline).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true) }
                    Button { submit() } label: {
                        Text(saved ? "验证并继续" : "登录").font(.body.weight(.semibold)).foregroundStyle(.white)
                            .frame(maxWidth: .infinity).padding(.vertical, 15)
                            .background(ChuannongTheme.green, in: RoundedRectangle(cornerRadius: 14))
                    }.buttonStyle(.plain)
                        .disabled(loading || challenge == nil || account.isEmpty || password.isEmpty || code.isEmpty)
                        .accessibilityIdentifier("school-auth-submit")
                    if saved { Button("修改登录密码") { saved = false; password = ""; field = .password }.font(.subheadline) }
                    if error != nil {
                        Button("打开学校认证页面") {
                            #if DEBUG
                            officialDiagnosticStart = Date()
                            #endif
                            officialAttempt = SchoolPortalAttempt(account: account)
                            official = true
                        }.font(.subheadline)
                    }
                }
            }.foregroundStyle(.primary).frame(maxWidth: 480, alignment: .leading).frame(maxWidth: .infinity)
                .padding(.horizontal, 24).padding(.top, 28).padding(.bottom, 24)
        }
        .background(Color(uiColor: .systemBackground))
        .navigationTitle(saved ? "学校验证" : "川农 e 登录").navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { task?.cancel(); dismiss() } } }
        .task {
            guard !initialized else { return }
            initialized = true
            account = school.sessionOwner ?? ""
            do {
                if let credential = try school.savedCredential() { account = credential.account; password = credential.password; saved = true }
            } catch { self.error = error.localizedDescription }
            await loadChallenge()
        }
        .onDisappear { if !official { task?.cancel(); password = ""; code = "" } }
        .onChange(of: phase) { _, value in if value != .active { task?.cancel() } }
        .fullScreenCover(isPresented: $official, onDismiss: {
            #if DEBUG
            let diagnosticStart = officialDiagnosticStart ?? Date()
            SchoolBindingDiagnostics.record("official.page.closed", since: diagnosticStart)
            #endif
            let attempt = officialAttempt
            guard attempt.confirmed else { return }
            submitting = true
            task = Task {
                defer { submitting = false }
                if school.network != .connected { await school.checkNetwork() }
                guard !Task.isCancelled else { return }
                #if DEBUG
                if school.network == .connected {
                    SchoolBindingDiagnostics.record("official.network.connected", since: diagnosticStart)
                } else {
                    SchoolBindingDiagnostics.record("official.network.unavailable", since: diagnosticStart)
                }
                #endif
                guard school.network == .connected else {
                    self.error = school.message ?? "校园 VPN 尚未连接，请检查网络后重试。"
                    return
                }
                do {
                    try await school.authenticateAcademicUnified(expectedOwner: attempt.expectedOwner, resumingBrowserSession: true)
                    #if DEBUG
                    SchoolBindingDiagnostics.record("official.binding.complete", since: diagnosticStart)
                    #endif
                    await finish()
                } catch {
                    #if DEBUG
                    SchoolBindingDiagnostics.record("official.binding.incomplete", since: diagnosticStart)
                    #endif
                    self.error = error.localizedDescription
                }
            }
        }) {
            NavigationStack { VPNAuthenticationView { officialAttempt.confirmed = true } }.environment(school)
        }
    }
    private func reloadChallenge() { task?.cancel(); task = Task { await loadChallenge() } }
    private func loadChallenge(preserving submissionError: String? = nil) async {
        loading = true; challenge = nil; code = ""; defer { loading = false }
        do { challenge = try await school.authenticationChallenge() }
        catch is CancellationError {} catch {
            guard !Task.isCancelled else { return }
            self.error = [submissionError, error.localizedDescription].compactMap { $0 }.joined(separator: "\n")
        }
    }
    private func submit() {
        guard !submitting, !loading, let challenge, !account.isEmpty, !password.isEmpty, !code.isEmpty else { return }
        field = nil; error = nil; submitting = true
        task = Task {
            defer { submitting = false }
            do {
                if let resume, school.sessionOwner != resume.owner { throw SchoolFailure.changed }
                try await school.authenticateUnified(SchoolCredential(account: account.trimmingCharacters(in: .whitespacesAndNewlines), password: password), code: code, challenge: challenge)
                await finish()
            } catch is CancellationError {} catch {
                guard !Task.isCancelled else { return }
                let message = error.localizedDescription
                self.error = message
                if SchoolFailure.reason(error) == .credentials { saved = false; password = "" }
                await loadChallenge(preserving: message)
            }
        }
    }
    private func finish() async {
        if let resume {
            do { try await school.resumeRefresh(resume) }
            catch is CancellationError { return }
            catch { self.error = error.localizedDescription; return }
        }
        guard !Task.isCancelled else { return }
        dismiss()
    }
}

private extension View {
    func authInput() -> some View {
        self.font(.body).foregroundStyle(.primary).padding(14)
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
    }
}
