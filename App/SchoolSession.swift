import Foundation
import Observation
import WebKit
import CryptoKit

#if DEBUG
enum SchoolBindingDiagnostics {
    static func record(_ event: StaticString, since start: Date) {
        let milliseconds = max(0, Int(Date().timeIntervalSince(start) * 1_000))
        print("[SchoolBinding] \(event) elapsed_ms=\(milliseconds)")
    }
}
#endif

enum CampusNetworkPhase: String { case unknown, checking, connected, notConnected }

struct SchoolAuthenticationRequest: Identifiable {
    let id = UUID()
    let page: SchoolPage
    let owner: String
}

@MainActor @Observable
final class SchoolSession {
    private(set) var identity:SchoolIdentity?
    private(set) var ssoOwner: String?
    var sessionOwner: String? { ssoOwner ?? identity?.studentID }
    private(set) var snapshot=AcademicSnapshot(owner:"")
    private(set) var route:AcademicRoute?
    private(set) var busy=false
    private(set) var restoring=true
    private(set) var network: CampusNetworkPhase = .unknown
    private(set) var resourceRoutes: [String: AcademicRoute] = [:]
    private var networkGeneration = 0
    private(set) var pendingImport: CourseBatch?
    private var academicRetryAfter = Date.distantPast
    var message:String?
    var errors:[String:String]=[:]
    var authenticationNeeded = Set<String>()
    var authenticationRequest: SchoolAuthenticationRequest?
    private(set) var dataStore=WKWebsiteDataStore.nonPersistent()
    private var authRealm:String?
    private var expiryCheckedAt=Date.distantPast
    private var checkingExpiry=false
    private var isVisualPreview=false
    var allowsPresenceReporting: Bool { !isVisualPreview }
    private var generation=0
    private var restored=false
    private var restoration:Task<Void,Never>?
    private var cookieObserver:SchoolCookieObserver?
    private var cookieSave:Task<Void,Never>?
    private var clearingCookies=false
    private let folder:URL
    private let transportConfiguration: URLSessionConfiguration
    private let loadPage: @MainActor (WKWebsiteDataStore, SchoolPageTarget, (@MainActor (URL) async throws -> URL?)?) async throws -> SchoolDocument
    private let loadPortal: @MainActor (WKWebsiteDataStore) async throws -> SchoolDocument
    var isBound:Bool{identity != nil}
    init(loadSaved: Bool = true, transportConfiguration: URLSessionConfiguration = .ephemeral,
         loadPortal: @escaping @MainActor (WKWebsiteDataStore) async throws -> SchoolDocument = { store in
             try await SchoolPageReader(dataStore: store).readPortal()
         },
         loadPage: @escaping @MainActor (WKWebsiteDataStore, SchoolPageTarget, (@MainActor (URL) async throws -> URL?)?) async throws -> SchoolDocument = { store, target, sso in
             try await SchoolPageReader(dataStore: store, ssoDestination: sso).read(target)
         }){
        self.transportConfiguration = transportConfiguration; self.loadPage = loadPage; self.loadPortal = loadPortal
        folder=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask)[0].appending(path:"Academic",directoryHint:.isDirectory)
        guard loadSaved else { isVisualPreview=true;restoring = false; restored = true; return }
        let observer=SchoolCookieObserver{[weak self] in self?.cookiesChanged()};cookieObserver=observer;dataStore.httpCookieStore.add(observer)
        do{
            try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
            var values=URLResourceValues();values.isExcludedFromBackup=true;var directory=folder;try directory.setResourceValues(values)
            if let data=try SecureStore.read("identity",realm:"school"){identity=try JSONDecoder().decode(SchoolIdentity.self,from:data)}
            if let data=try SecureStore.read("ssoOwner",realm:"school"),let owner=String(data:data,encoding:.utf8),SchoolSSOEnvelope.validOwner(owner){ssoOwner=owner}
            if let data=try SecureStore.read("route",realm:"school"){route=try JSONDecoder().decode(AcademicRoute.self,from:data)}
            if let data=try SecureStore.read("resources",realm:"school"){resourceRoutes=(try? JSONDecoder().decode([String:AcademicRoute].self,from:data)) ?? [:]}
            if let data=try SecureStore.read("authRealm",realm:"school"),let value=String(data:data,encoding:.utf8),SchoolSSORequest.validProxyRealm(value){authRealm=value}
            if let identity{snapshot=load(owner:identity.studentID)}
        }catch{message=error.localizedDescription}
    }
    func restore() async {
        guard !restored else{return}
        if let restoration{await restoration.value;return}
        let epoch=generation
        let task=Task { @MainActor in
            defer {if epoch==generation{restored=true;restoring=false}}
            do {
                if let data=try SecureStore.read("cookies",realm:"school") {
                    let live=await dataStore.httpCookieStore.allCookies()
                    let keys=Set(live.map{[$0.domain,$0.path,$0.name].joined(separator:"\u{001f}")})
                    for cookie in try SchoolCookieSnapshot.decode(data) {
                        guard epoch==generation,!clearingCookies else{return}
                        if !keys.contains([cookie.domain,cookie.path,cookie.name].joined(separator:"\u{001f}")){await dataStore.httpCookieStore.setCookie(cookie)}
                    }
                }
            }catch{if epoch==generation{message=error.localizedDescription}}
        }
        restoration=task;await task.value;restoration=nil
    }
    func persistCookies() async throws {
        guard !isVisualPreview,restored,!clearingCookies else{return};let epoch=generation
        let cookies=await dataStore.httpCookieStore.allCookies()
        guard epoch==generation,!clearingCookies else{return}
        try SecureStore.write(SchoolCookieSnapshot.encode(cookies),key:"cookies",realm:"school")
    }
    private func cookiesChanged() {
        guard restored,!clearingCookies else{return};let epoch=generation
        cookieSave?.cancel();cookieSave=Task { do {try await Task.sleep(for:.milliseconds(250));guard epoch==generation else{return};try await persistCookies()}catch{} }
    }
    func observeVPNRealm(_ url: URL) {
        guard !isVisualPreview, !clearingCookies, let realm = SchoolSSORequest.vpnRealm(url), authRealm != realm else { return }
        authRealm = realm
        try? SecureStore.write(Data(realm.utf8), key: "authRealm", realm: "school")
    }
    func observe(_ document: SchoolDocument) {
        guard !isVisualPreview,let current=URL(string:document.url),SchoolURLPolicy.allows(current) else{return}
        observeVPNRealm(current)
        let resources = document.portalResourceRoutes
        if !resources.isEmpty {
            resourceRoutes.merge(resources) { _, discovered in discovered }
            if let academic = resources["jiaowu.sicau.edu.cn"] { route = academic }
            try? SecureStore.write(JSONEncoder().encode(resourceRoutes),key:"resources",realm:"school")
        }
        if current.path.hasSuffix(AcademicRoute.loginPath),document.academicLogin == true || document.academicUnifiedLogin == true,let discovered=AcademicRoute(resourceURL:current){route=discovered;resourceRoutes["jiaowu.sicau.edu.cn"]=discovered}
        if let route{try? SecureStore.write(JSONEncoder().encode(route),key:"route",realm:"school")}
    }
    func resolved(_ direct:URL)->URL? {
        guard SchoolURLPolicy.allows(direct),let host=direct.host,let mapped=resourceRoutes[host] else{return nil}
        let c=URLComponents(url:direct,resolvingAgainstBaseURL:false)!
        return URL(string:"https://webvpn.sicau.edu.cn"+mapped.prefix+c.percentEncodedPath+(c.percentEncodedQuery.map{"?"+$0} ?? "")+(c.percentEncodedFragment.map{"#"+$0} ?? ""))
    }
    func canonicalSchoolURL(_ url: URL) -> URL {
        guard url.host=="webvpn.sicau.edu.cn",let components=URLComponents(url:url,resolvingAgainstBaseURL:false) else {return url}
        for (host,route) in resourceRoutes where route.contains(url) {
            var canonical=URLComponents();canonical.scheme="https";canonical.host=host
            canonical.percentEncodedPath=String(components.percentEncodedPath.dropFirst(route.prefix.count))
            canonical.percentEncodedQuery=components.percentEncodedQuery;canonical.percentEncodedFragment=components.percentEncodedFragment
            return canonical.url ?? url
        }
        return url
    }
    func checkNetwork() async {
        guard !isVisualPreview else{return};await restore();networkGeneration+=1;let epoch=networkGeneration;let sessionEpoch=generation;network = .checking
        do {
            var portal = try await loadPortal(dataStore)
            try Task.checkCancellation(); guard epoch == networkGeneration, sessionEpoch == generation else { return }
            if portal.connectedAcademicRoute == nil, let owner = sessionOwner {
                // Reconnect VPN through the same existing 川农 e identity. No password
                // submission and no assumption about the academic page's login state.
                if try await broker(owner: owner).restoreVPN(owner: owner, proxy: authRealm) {
                    portal = try await loadPortal(dataStore)
                }
            }
            try Task.checkCancellation();guard epoch==networkGeneration, sessionEpoch==generation else{return}
            guard portal.connectedAcademicRoute != nil else {
                network = .notConnected; message = nil; return
            }
            observe(portal)
            try await persistCookies()
            try Task.checkCancellation()
            guard epoch == networkGeneration, sessionEpoch == generation else { return }
            network = .connected
            message = nil
        } catch is CancellationError {if epoch==networkGeneration{network = .unknown}}
        catch {if epoch==networkGeneration{network = .unknown;message="检测未完成，请检查网络后重试"}}
    }
    func confirmDisplayedPortal(_ displayedRoute: AcademicRoute, in store: WKWebsiteDataStore) -> Bool {
        guard !isVisualPreview, !clearingCookies, store === dataStore, displayedRoute == route else { return false }
        networkGeneration += 1
        network = .connected
        message = nil
        return true
    }
    func authenticateAcademicUnified(expectedOwner: String? = nil, resumingBrowserSession: Bool = false) async throws {
        guard !isVisualPreview, !busy, let route, network == .connected else { throw SchoolFailure.vpn }
        busy = true; defer { busy = false }; let epoch = generation
        guard let owner = try await confirmUnifiedSession(expectedOwner: expectedOwner) else { throw SchoolFailure.unifiedAuthentication }
        let verified = try await restoreAcademicSession(route: route, owner: owner, resumingBrowserSession: resumingBrowserSession)
        guard epoch == generation else { throw CancellationError() }
        try await storeBinding(verified, route: route)
    }
    func savedCredential() throws -> SchoolCredential? {
        guard !isVisualPreview, let data = try SecureStore.read("unifiedCredential", realm: "school") else { return nil }
        let credential = try JSONDecoder().decode(SchoolCredential.self, from: data)
        return credential.belongs(to: sessionOwner) ? credential : nil
    }
    func authenticationChallenge() async throws -> SchoolChallenge {
        guard !isVisualPreview else { throw SchoolFailure.cancelled }
        await restore(); let epoch = generation
        let auth = SchoolSSOBroker(store: dataStore.httpCookieStore, configuration: transportConfiguration) { [weak self] in
            self?.generation == epoch && self?.clearingCookies == false
        }
        return try await SchoolBindingTimeout.captcha.run { try await auth.challenge() }
    }
    func authenticateUnified(_ credential: SchoolCredential, code: String, challenge: SchoolChallenge) async throws {
        guard !isVisualPreview, !busy else { throw SchoolFailure.cancelled }
        guard sessionOwner == nil || sessionOwner == credential.account else { throw SchoolFailure.changed }
        busy = true; defer { busy = false }; let epoch = generation
        let firstBinding = !isBound
        let owner = credential.account
        #if DEBUG
        let diagnosticStart = Date()
        var diagnosticStage: StaticString = "native.cas.incomplete"
        defer { SchoolBindingDiagnostics.record(diagnosticStage, since: diagnosticStart) }
        #endif
        await restore()
        let auth = SchoolSSOBroker(store: dataStore.httpCookieStore, configuration: transportConfiguration) { [weak self] in
            self?.generation == epoch && self?.clearingCookies == false
        }
        do {
            try await SchoolBindingTimeout.login.run {
                try await auth.login(credential, code: code, challenge: challenge)
            }
        }
        catch {
            if epoch == generation, SchoolFailure.reason(error) == .credentials {
                try SecureStore.write(nil, key: "unifiedCredential", realm: "school")
            }
            throw error
        }
        #if DEBUG
        SchoolBindingDiagnostics.record("native.cas.accepted", since: diagnosticStart)
        diagnosticStage = "native.session.incomplete"
        #endif
        try Task.checkCancellation(); guard epoch == generation else { throw CancellationError() }
        try SecureStore.write(JSONEncoder().encode(credential), key: "unifiedCredential", realm: "school")
        try SecureStore.write(Data(credential.account.utf8), key: "ssoOwner", realm: "school")
        ssoOwner = credential.account
        try await persistCookies()
        #if DEBUG
        SchoolBindingDiagnostics.record("native.session.saved", since: diagnosticStart)
        diagnosticStage = "native.vpn.incomplete"
        #endif

        @MainActor func verifyPortal(_ portal: SchoolDocument, resumingBrowserSession: Bool) async throws -> SchoolAuthentication.VerifiedBinding {
            try checkBindingSession(owner: owner, epoch: epoch)
            #if DEBUG
            SchoolBindingDiagnostics.record("native.portal.observed", since: diagnosticStart)
            diagnosticStage = "native.academic_route.incomplete"
            #endif
            guard let route = portal.connectedAcademicRoute else {
                #if DEBUG
                SchoolBindingDiagnostics.record("native.academic_route.missing", since: diagnosticStart)
                #endif
                throw SchoolFailure.vpn
            }
            observe(portal)
            #if DEBUG
            SchoolBindingDiagnostics.record("native.academic_route.found", since: diagnosticStart)
            diagnosticStage = "native.academic.incomplete"
            #endif
            network = .connected
            let verified = try await restoreAcademicSession(route: route, owner: owner, resumingBrowserSession: resumingBrowserSession)
            return (route, verified)
        }

        let binding = try await SchoolAuthentication.verifyBinding(firstBinding: firstBinding) {
            try checkBindingSession(owner: owner, epoch: epoch)
            let vpnReady = try await SchoolBindingTimeout.vpn.run { try await auth.restoreVPN(owner: owner, proxy: authRealm) }
            guard vpnReady else {
                #if DEBUG
                SchoolBindingDiagnostics.record("native.vpn.not_restored", since: diagnosticStart)
                #endif
                throw SchoolFailure.vpn
            }
            #if DEBUG
            SchoolBindingDiagnostics.record("native.vpn.restored", since: diagnosticStart)
            diagnosticStage = "native.portal.incomplete"
            #endif
            try checkBindingSession(owner: owner, epoch: epoch)
            let portal = try await SchoolBindingTimeout.portal.run { try await loadPortal(dataStore) }
            return try await verifyPortal(portal, resumingBrowserSession: false)
        } webRecovery: {
            try checkBindingSession(owner: owner, epoch: epoch)
            #if DEBUG
            SchoolBindingDiagnostics.record(diagnosticStage, since: diagnosticStart)
            SchoolBindingDiagnostics.record("native.web_recovery.started", since: diagnosticStart)
            diagnosticStage = "native.portal.incomplete"
            var recoveryResult: StaticString = "native.web_recovery.incomplete"
            defer { SchoolBindingDiagnostics.record(recoveryResult, since: diagnosticStart) }
            #endif
            let portal = try await SchoolBindingTimeout.portal.run {
                try await loadSessionPage(.bindingPortal, owner: owner, epoch: epoch)
            }
            let recovered = try await verifyPortal(portal, resumingBrowserSession: true)
            #if DEBUG
            recoveryResult = "native.web_recovery.complete"
            #endif
            return recovered
        }
        #if DEBUG
        SchoolBindingDiagnostics.record("native.academic.verified", since: diagnosticStart)
        diagnosticStage = "native.binding.incomplete"
        #endif
        try checkBindingSession(owner: owner, epoch: epoch)
        try await storeBinding(binding.identity, route: binding.route)
        #if DEBUG
        diagnosticStage = "native.binding.complete"
        #endif
    }
    private func checkBindingSession(owner: String, epoch: Int) throws {
        try Task.checkCancellation()
        guard generation == epoch, sessionOwner == owner, !clearingCookies else { throw CancellationError() }
    }
    private func loadSessionPage(_ target: SchoolPageTarget, owner: String, epoch: Int) async throws -> SchoolDocument {
        try checkBindingSession(owner: owner, epoch: epoch)
        return try await loadPage(dataStore, target) { [weak self] url in
            guard let self else { throw CancellationError() }
            try self.checkBindingSession(owner: owner, epoch: epoch)
            let destination: URL?
            if target.resumesBrowserSession {
                destination = try await self.browserSSODestination(url)
            } else {
                destination = try await self.ssoDestination(url)
            }
            try self.checkBindingSession(owner: owner, epoch: epoch)
            return destination
        }
    }
    private func restoreAcademicSession(route: AcademicRoute, owner: String, resumingBrowserSession: Bool = false) async throws -> SchoolIdentity {
        #if DEBUG
        let diagnosticStart = Date()
        var diagnosticStage: StaticString = "academic.sso.incomplete"
        defer { SchoolBindingDiagnostics.record(diagnosticStage, since: diagnosticStart) }
        #endif
        let epoch = generation
        let target: SchoolPageTarget = resumingBrowserSession ? .bindingAcademic(route) : .document(route.url(path: AcademicRoute.unifiedLoginPath))
        _ = try await SchoolBindingTimeout.academic.run { try await loadSessionPage(target, owner: owner, epoch: epoch) }
        try checkBindingSession(owner: owner, epoch: epoch)
        #if DEBUG
        SchoolBindingDiagnostics.record("academic.sso.returned", since: diagnosticStart)
        diagnosticStage = "academic.identity.incomplete"
        #endif
        let verified: SchoolIdentity
        do {
            let document = try await SchoolBindingTimeout.identity.run { try await read(route.url(path: SchoolPage.identity.path)) }
            try checkBindingSession(owner: owner, epoch: epoch)
            guard document.challengeRequired != true else { throw SchoolFailure.verification }
            verified = try SchoolParser.identity(document)
        }
        catch where [.expired, .vpn].contains(SchoolFailure.reason(error) ?? .structure) { throw SchoolFailure.unifiedAuthentication }
        guard verified.studentID == owner else { throw SchoolFailure.changed }
        try await persistCookies()
        #if DEBUG
        diagnosticStage = "academic.identity.verified"
        #endif
        return verified
    }
    private func storeBinding(_ verified: SchoolIdentity, route: AcademicRoute) async throws {
        let epoch = generation
        try await persistCookies()
        try Task.checkCancellation()
        guard epoch == generation, self.route == route, sessionOwner == verified.studentID else { throw SchoolFailure.changed }
        // School no longer accepts a separate academic password. Remove any obsolete saved one.
        try SecureStore.write(nil, key: "academicCredential", realm: "school")
        try SecureStore.write(JSONEncoder().encode(route), key: "route", realm: "school")
        try SecureStore.write(JSONEncoder().encode(verified), key: "identity", realm: "school")
        identity = verified; snapshot = load(owner: verified.studentID); academicRetryAfter = .distantPast
        pendingImport = nil; message = nil; errors = [:]; authenticationNeeded = []; reschedule()
    }
    func academicWebEntry() async throws -> URL {
        guard !isVisualPreview, let identity, let route else { throw SchoolFailure.identity }
        while busy { try await Task.sleep(for: .milliseconds(100)) }
        try Task.checkCancellation()
        guard self.identity?.studentID == identity.studentID, self.route == route else { throw SchoolFailure.changed }
        busy = true; defer { busy = false }; let epoch = generation
        await restore()
        _ = try await verifiedIdentity(route: route, owner: identity.studentID)
        guard epoch == generation, self.identity?.studentID == identity.studentID else { throw CancellationError() }
        try await persistCookies()
        return route.url(path: SchoolPage.identity.path)
    }
    func verifyBinding(expected:String?=nil) async throws{
        guard !isVisualPreview,!busy,let route else{throw SchoolFailure.vpn};busy=true;defer{busy=false};let epoch=generation
        guard let owner = try await confirmUnifiedSession() else { throw SchoolFailure.unifiedAuthentication }
        let document=try await read(route.url(path:SchoolPage.identity.path))
        let verified=try SchoolParser.identity(document)
        if let expected,verified.studentID != expected{throw SchoolFailure.changed}
        guard owner == verified.studentID else {throw SchoolFailure.changed}
        guard epoch==generation else{throw CancellationError()}
        try await storeBinding(verified, route: route)
    }
    func syncAfterBinding() async {
        guard !isVisualPreview,let owner=identity?.studentID else{return}
        for page in [SchoolPage.courses,.grades,.exams] {
            // Initial data belongs to the signed-in foreground session, not the
            // binding screen. Wait for authentication or a manual refresh rather
            // than silently skipping a page while another school request is busy.
            while busy {
                guard !Task.isCancelled,identity?.studentID==owner else{return}
                do { try await Task.sleep(for:.milliseconds(100)) } catch { return }
            }
            guard !Task.isCancelled,identity?.studentID==owner else{return}
            if snapshot.updated[page.rawValue]==nil{await sync(page, interactive: false)}
            if authenticationNeeded.contains(page.rawValue) { return }
        }
    }
    func sync(_ page:SchoolPage, interactive: Bool = true) async{
        guard !isVisualPreview,!busy,let identity,let route else{return};busy=true;defer{busy=false};let epoch=generation
        do{
            let proof=try await verifiedIdentity(route:route,owner:identity.studentID)
            guard proof.studentID==identity.studentID else{throw SchoolFailure.changed}
            let document=try await read(route.url(path:page == .grades ? "/xuesheng/chengji/chengji/bchengjike.asp" : page.path))
            guard epoch==generation else{throw CancellationError()}
            var next=snapshot
            switch page{
            case .courses:
                let batch=try SchoolParser.courses(document)
                next.receive(batch)
                if next.termStarts[batch.term]==nil,let first=BundledAcademic.firstMonday(batch.term,snapshot:next){next.termStarts[batch.term]=first}
            case .grades:
                var transcript=try TranscriptParser.transcript(document,owner:identity.studentID)
                do { transcript.ranking=try TranscriptParser.ranking(await read(route.url(path:"/xuesheng/chengji/chengji/zytongbf.asp")),owner:identity.studentID); errors["ranking"]=nil }
                catch is CancellationError {throw CancellationError()}
                catch {
                    errors["ranking"]=error.localizedDescription
                    if snapshot.transcript != nil { throw APIError.server(422,"排名获取未完成，已保留上次完整成绩数据") }
                }
                next.transcript=transcript;next.grades=transcript.courses;next.updated[page.rawValue] = .now
            case .exams:next.exams=try SchoolParser.exams(document);next.updated[page.rawValue] = .now
            case .identity:break
            }
            guard epoch==generation,identity.studentID==self.identity?.studentID else{throw CancellationError()}
            try save(next);snapshot=next;network = .connected;errors[page.rawValue]=nil;authenticationNeeded.remove(page.rawValue);if page == .courses{reschedule()};try await persistCookies()
        } catch is CancellationError {} catch {
            if epoch == generation {
                errors[page.rawValue] = error.localizedDescription
                if SchoolAuthentication.requiresAuthentication(error) {
                    authenticationNeeded.insert(page.rawValue)
                    if interactive { authenticationRequest = SchoolAuthenticationRequest(page: page, owner: identity.studentID) }
                } else { authenticationNeeded.remove(page.rawValue) }
            }
        }
    }
    func resumeRefresh(_ request: SchoolAuthenticationRequest) async throws {
        while busy { try await Task.sleep(for: .milliseconds(100)) }
        try Task.checkCancellation()
        guard identity?.studentID == request.owner else { throw SchoolFailure.changed }
        await sync(request.page, interactive: false)
    }
    private func verifiedIdentity(route: AcademicRoute, owner: String) async throws -> SchoolIdentity {
        let epoch = generation
        do {
            let proof = try await readIdentity(route: route, owner: owner)
            guard proof.studentID == owner else { throw SchoolFailure.changed }
            guard epoch == generation, let current = identity, current.studentID == owner else { throw CancellationError() }
            var updated = proof; updated.verifiedAt = current.verifiedAt
            if updated != current { try SecureStore.write(JSONEncoder().encode(updated), key: "identity", realm: "school"); identity = updated }
            return proof
        } catch where SchoolAuthentication.canRecover(error) {
            guard Date.now >= academicRetryAfter else { throw SchoolFailure.autoLoginCooldown }
            guard epoch == generation, identity?.studentID == owner else { throw CancellationError() }
            academicRetryAfter = Date.now.addingTimeInterval(60)
            let proof: SchoolIdentity
            do { proof = try await restoreAcademicSession(route: route, owner: owner) }
            catch {
                // An expired VPN/CAS session must continue directly into authentication.
                // The school currently requires a fresh user-completed captcha for password login.
                academicRetryAfter = .distantPast
                throw error
            }
            guard epoch == generation, identity?.studentID == owner else { throw CancellationError() }
            try SecureStore.write(nil, key: "academicCredential", realm: "school")
            guard epoch == generation, let current = identity, current.studentID == owner else { throw CancellationError() }
            var updated = proof; updated.verifiedAt = current.verifiedAt
            if updated != current { try SecureStore.write(JSONEncoder().encode(updated), key: "identity", realm: "school"); identity = updated }
            return proof
        }
    }
    private func broker(owner:String)->SchoolSSOBroker {
        let epoch=generation
        return SchoolSSOBroker(store:dataStore.httpCookieStore, configuration: transportConfiguration){[weak self] in guard let self else{return false};return epoch==self.generation && self.sessionOwner==owner && !self.clearingCookies}
    }
    @discardableResult func confirmUnifiedSession(expectedOwner: String? = nil) async throws -> String? {
        guard !isVisualPreview else { return nil }; await restore(); let epoch=generation
        if let expectedOwner, let sessionOwner, expectedOwner != sessionOwner { throw SchoolFailure.changed }
        let broker=SchoolSSOBroker(store:dataStore.httpCookieStore, configuration: transportConfiguration){[weak self] in self?.generation==epoch && self?.clearingCookies==false}
        if authRealm==nil,let discovered=try? await broker.discoverProxy(){authRealm=discovered;try SecureStore.write(Data(discovered.utf8),key:"authRealm",realm:"school")}
        guard let owner=try await broker.authenticatedOwner(proxy:authRealm,expected:expectedOwner ?? sessionOwner) else { return nil }
        guard epoch==generation else {throw CancellationError()}
        try SecureStore.write(Data(owner.utf8),key:"ssoOwner",realm:"school");ssoOwner=owner
        try await persistCookies();return owner
    }
    func ssoDestination(_ url:URL) async throws->URL? {
        guard !isVisualPreview,let request=SchoolSSORequest(url) else{return nil}
        await restore()
        if sessionOwner==nil {_ = try await confirmUnifiedSession()}
        guard let owner=sessionOwner else{return nil}
        let broker=broker(owner:owner)
        if let realm = SchoolSSORequest.vpnRealm(url) {
            if authRealm != realm {
                try SecureStore.write(Data(realm.utf8), key: "authRealm", realm: "school")
                authRealm = realm
            }
        } else if authRealm == nil, let discovered = try? await broker.discoverProxy() {
            try SecureStore.write(Data(discovered.utf8), key: "authRealm", realm: "school")
            authRealm = discovered
        }
        let result=try await broker.callback(request,owner:owner,proxy:authRealm)
        try await persistCookies()
        if let result, request.service.host == "jiaowu.sicau.edu.cn" {
            guard let routed = resolved(result), route?.contains(routed) == true else { throw SchoolFailure.vpn }
            return routed
        }
        return result
    }
    func browserSSODestination(_ url: URL) async throws -> URL {
        let callback = try await ssoDestination(url)
        return callback ?? SchoolSSORequest.reuseURL(url) ?? url
    }
    func checkSessionExpiry() async {
        guard !isVisualPreview,!checkingExpiry,!busy,let owner=sessionOwner,Date.now.timeIntervalSince(expiryCheckedAt)>=60 else{return}
        await restore();checkingExpiry=true;expiryCheckedAt = .now;defer{checkingExpiry=false}
        do{if try await broker(owner:owner).checkNearExpiry(owner:owner,proxy:authRealm){try await persistCookies()}}
        catch is CancellationError{}catch{} // A failed check is not proof of logout; retain all current sessions.
    }
    private func readIdentity(route:AcademicRoute,owner:String) async throws->SchoolIdentity {
        do{return try SchoolParser.identity(await read(route.url(path:SchoolPage.identity.path)))}
        catch let error as SchoolFailure where error == .vpn {
            let broker=broker(owner:owner)
            if authRealm==nil,let discovered=try? await broker.discoverProxy(){authRealm=discovered;try SecureStore.write(Data(discovered.utf8),key:"authRealm",realm:"school")}
            guard try await broker.restoreVPN(owner:owner,proxy:authRealm) else{throw error}
            try await persistCookies()
            return try SchoolParser.identity(await read(route.url(path:SchoolPage.identity.path)))
        }
    }
    func cancelImport(){pendingImport=nil}
    func stageTimetable(_ document:SchoolDocument) async throws {
        guard !busy,let identity,let route,let url=URL(string:document.url),route.contains(url) else{throw SchoolFailure.identity}
        busy=true;defer{busy=false};let epoch=generation
        _ = try await verifiedIdentity(route:route,owner:identity.studentID)
        let batch=try TimetableImportParser.parse(document)
        guard epoch==generation else{throw CancellationError()};pendingImport=batch
    }
    func importCourses(_ batch:CourseBatch) throws {
        guard isBound,let pendingImport,pendingImport.term==batch.term || TimetableRules.validTerm(batch.term) else{throw SchoolFailure.identity}
        guard TimetableRules.validTerm(batch.term),batch.courses.allSatisfy({$0.term==batch.term && (try? $0.validate()) != nil}) else{throw SchoolFailure.time}
        var next=snapshot;next.receive(batch,reviewedImport:true)
        if next.termStarts[batch.term]==nil,let first=BundledAcademic.firstMonday(batch.term,snapshot:next){next.termStarts[batch.term]=first}
        try save(next);snapshot=next;self.pendingImport=nil;reschedule()
    }
    func saveCourse(_ course:Course) throws{try course.validate();guard isBound,course.source=="MANUAL",!snapshot.courses.contains(where:{$0.id==course.id && $0.source != "MANUAL"}) else{throw SchoolFailure.identity};var next=snapshot;next.courses.removeAll{$0.id==course.id};next.courses.append(course);if next.term.isEmpty{next.term=course.term};try save(next);snapshot=next;reschedule()}
    func removeCourse(_ course:Course) throws{guard course.source == "MANUAL" else{return};var next=snapshot;next.courses.removeAll{$0.id==course.id};try save(next);snapshot=next;reschedule()}
    func setTermStart(_ date:Date,term:String) throws{guard TimetableRules.validTerm(term) else{throw SchoolFailure.time};var next=snapshot;next.termStarts[term]=date;try save(next);snapshot=next;reschedule()}
    func setAdmissionYear(_ year:Int) throws{guard isBound,(2000...AcademicCalendarRules.calendar.component(.year,from:.now)).contains(year) else{throw SchoolFailure.identity};var next=snapshot;next.admissionYear=year;try save(next);snapshot=next}
    func forget() async throws{
        guard !isVisualPreview else{return}
        generation+=1;clearingCookies=true;academicRetryAfter = .distantPast;cookieSave?.cancel();restoration?.cancel();defer{clearingCookies=false;restored=true;restoring=false}
        networkGeneration+=1;network = .unknown;resourceRoutes=[:]
        authenticationRequest = nil
        for key in ["identity","ssoOwner","route","cookies","resources","academicCredential","unifiedCredential","authRealm"]{try SecureStore.write(nil,key:key,realm:"school")}
        for cookie in await dataStore.httpCookieStore.allCookies(){await dataStore.httpCookieStore.deleteCookie(cookie)}
        await dataStore.removeData(ofTypes:WKWebsiteDataStore.allWebsiteDataTypes(),modifiedSince:.distantPast)
        if let cookieObserver{dataStore.httpCookieStore.remove(cookieObserver)}
        dataStore=WKWebsiteDataStore.nonPersistent();if let cookieObserver{dataStore.httpCookieStore.add(cookieObserver)};authRealm=nil
        identity=nil;ssoOwner=nil;route=nil;snapshot=AcademicSnapshot(owner:"");pendingImport=nil;message=nil;errors=[:];authenticationNeeded=[];reschedule()
    }
    func clearLearningCaches() throws {
        guard !isVisualPreview else{return}
        generation += 1
        let files = (try? FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:nil)) ?? []
        for url in files where url.pathExtension == "json" {
            guard let data=try? Data(contentsOf:url),let old=try? JSONDecoder().decode(AcademicSnapshot.self,from:data),file(owner:old.owner)==url else{continue}
            var empty=AcademicSnapshot(owner:old.owner);empty.admissionYear=old.admissionYear
            try save(empty)
        }
        var empty=AcademicSnapshot(owner:identity?.studentID ?? "");empty.admissionYear=snapshot.admissionYear
        snapshot=empty;pendingImport=nil;errors=[:];authenticationNeeded=[];reschedule()
    }
    func clearCurrentData() throws{guard let identity else{return};let next=AcademicSnapshot(owner:identity.studentID);try save(next);snapshot=next;reschedule()}
    private func reschedule(){guard !isVisualPreview else{return};let current=snapshot;try? SchoolWidgets.update(current);Task{_ = try? await CourseNotifications.rebuild(current)}}
    private func file(owner:String)->URL{let digest=SHA256.hash(data:Data(owner.utf8)).map{String(format:"%02x",$0)}.joined();return folder.appending(path:digest+".json")}
    private func load(owner:String)->AcademicSnapshot{guard let data=try? Data(contentsOf:file(owner:owner)),let value=try? JSONDecoder().decode(AcademicSnapshot.self,from:data),value.owner==owner else{return AcademicSnapshot(owner:owner)};return value}
    private func save(_ value:AcademicSnapshot)throws{guard !isVisualPreview else{return};guard !value.owner.isEmpty else{throw SchoolFailure.identity};try JSONEncoder().encode(value).write(to:file(owner:value.owner),options:[.atomic,.completeFileProtection])}
    private func read(_ url:URL) async throws->SchoolDocument{
        guard !isVisualPreview else{throw SchoolFailure.cancelled};await restore()
        let document=try await loadPage(dataStore,.document(url),nil)
        guard let final=URL(string:document.url) else{throw SchoolFailure.structure}
        if SchoolSSORequest(final) != nil || final.host=="auth.sicau.edu.cn" || (final.host=="webvpn.sicau.edu.cn" && ["/","/login","/wui","/wui/","/portal","/m/portal"].contains(final.path)) {throw SchoolFailure.vpn}
        if document.authenticationRequired && document.academicLogin == true && !url.path.hasSuffix(AcademicRoute.loginPath){throw SchoolFailure.expired}
        guard final.host==url.host,final.path==url.path else {throw SchoolFailure.structure}
        return document
    }
}

@MainActor final class SchoolPageReader:NSObject,WKNavigationDelegate,WKUIDelegate{
    let web:WKWebView
    private var continuation:CheckedContinuation<SchoolDocument,Error>?
    private var timeout:Task<Void,Never>?
    private var bindingInspection: Task<Void, Never>?
    private var committedNavigation: WKNavigation?
    private var verificationPage: URL?
    private let ssoDestination: (@MainActor (URL) async throws -> URL?)?
    private var ssoTask: Task<Void, Never>?
    private var ssoAttempts = Set<String>()
    private var redirectingSSO = false
    init(dataStore:WKWebsiteDataStore, ssoDestination: (@MainActor (URL) async throws -> URL?)? = nil){self.ssoDestination=ssoDestination;let c=WKWebViewConfiguration();c.websiteDataStore=dataStore;web=WKWebView(frame:.zero,configuration:c);super.init();web.navigationDelegate=self;web.uiDelegate=self}
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo) async {
        finish(.failure(SchoolLoginIssue(message: message, sensitiveValues: [])))
    }
    func read(_ target: SchoolPageTarget) async throws -> SchoolDocument {
        let url = target.url
        guard SchoolURLPolicy.allows(url) else{throw SchoolFailure.structure}
        return try await withTaskCancellationHandler{
            try await withCheckedThrowingContinuation{continuation in
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation=continuation
                timeout = Task {
                    do { try await Task.sleep(for: .seconds(25)) } catch { return }
                    if let verificationPage, verificationPage == web.url {
                        finish(.failure(SchoolFailure.verification))
                    } else {
                        finish(.failure(URLError(.timedOut)))
                    }
                }
                if target.resumesBrowserSession || url == AcademicRoute.portal {
                    bindingInspection = Task { await inspectBindingPage(target) }
                }
                web.load(URLRequest(url:url))
            }
        }onCancel:{Task{@MainActor in self.finish(.failure(CancellationError()))}}
    }
    private func inspectBindingPage(_ target: SchoolPageTarget) async {
        // The CAS page can render a form while JavaScript is still restoring the session.
        // Keep the web view alive across redirects and delayed rendering.
        while !Task.isCancelled {
            if let navigation = committedNavigation, ssoTask == nil, let url = web.url,
               let page = try? await Self.document(web), !Task.isCancelled,
               committedNavigation === navigation, ssoTask == nil, web.url == url, URL(string: page.url) == url {
                if target.reached(by: page, isLoading: web.isLoading) {
                    finish(.success(page))
                    return
                }
                let awaitingAuthentication = page.authenticationRequired || page.challengeRequired == true || SchoolServiceNavigation.authentication(url)
                verificationPage = awaitingAuthentication ? url : nil
            }
            do { try await Task.sleep(for: .milliseconds(500)) } catch { return }
        }
    }
    func webView(_ webView:WKWebView,decidePolicyFor navigationAction:WKNavigationAction,decisionHandler:@escaping @MainActor @Sendable (WKNavigationActionPolicy)->Void){
        guard let url=navigationAction.request.url,SchoolURLPolicy.allows(url) else{decisionHandler(.cancel);finish(.failure(SchoolFailure.structure));return}
        if ssoDestination != nil, continuation == nil { decisionHandler(.cancel); return }
        let mainFrame = navigationAction.targetFrame?.isMainFrame != false
        if mainFrame, bindingInspection != nil {
            ssoTask?.cancel()
            ssoTask = nil
            verificationPage = nil
        }
        if mainFrame, navigationAction.request.httpMethod == "GET", let ssoDestination, let request = SchoolSSORequest(url) {
            if bindingInspection != nil, ssoAttempts.contains(request.attemptKey) {
                // Let the official CAS page handle its own session-reuse URL.
                decisionHandler(.allow)
                return
            }
            redirectingSSO = true
            decisionHandler(.cancel)
            guard ssoTask == nil else { return }
            guard ssoAttempts.count < 3, ssoAttempts.insert(request.attemptKey).inserted else { finish(.failure(SchoolFailure.unifiedAuthentication)); return }
            ssoTask = Task {
                do {
                    guard let destination = try await ssoDestination(url) else { throw SchoolFailure.unifiedAuthentication }
                    try Task.checkCancellation()
                    guard continuation != nil else { return }
                    guard SchoolURLPolicy.allows(destination) else { throw SchoolFailure.structure }
                    ssoTask = nil
                    webView.load(URLRequest(url: destination))
                } catch {
                    guard !Task.isCancelled else { return }
                    finish(.failure(error))
                }
            }
            return
        }
        decisionHandler(.allow)
    }
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if bindingInspection != nil, ssoDestination != nil, action.targetFrame == nil, let url = action.request.url, SchoolURLPolicy.allows(url) {
            webView.load(action.request)
        }
        return nil
    }
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        committedNavigation = nil
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        committedNavigation = navigation
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard bindingInspection == nil, ssoTask == nil, continuation != nil else { return }
        let url = webView.url
        Task {
            do {
                let page = try await Self.document(webView)
                guard ssoTask == nil, webView.url == url else { return }
                finish(.success(page))
            } catch {
                if ssoTask == nil, webView.url == url { finish(.failure(error)) }
            }
        }
    }
    func webView(_ webView:WKWebView,didFail navigation:WKNavigation!,withError error:Error){navigationFailed(error)}
    func webView(_ webView:WKWebView,didFailProvisionalNavigation navigation:WKNavigation!,withError error:Error){navigationFailed(error)}
    private func navigationFailed(_ error: Error) {
        let ns = error as NSError
        // WebKit reports our deliberate CAS interception as a policy interruption (102).
        // Only suppress that interruption while this reader is completing the same SSO request.
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        if redirectingSSO && ns.domain == "WebKitErrorDomain" && ns.code == 102 { return }
        finish(.failure(error))
    }
    private func finish(_ result: Result<SchoolDocument, Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timeout?.cancel()
        timeout = nil
        bindingInspection?.cancel()
        bindingInspection = nil
        committedNavigation = nil
        verificationPage = nil
        ssoTask?.cancel()
        ssoTask = nil
        redirectingSSO = false
        web.stopLoading()
        continuation.resume(with: result)
    }
    func readPortal() async throws -> SchoolDocument {
        var document=try await read(.document(AcademicRoute.portal))
        for _ in 0..<6 {
            if document.authenticationRequired || document.challengeRequired == true || document.connectedAcademicRoute != nil { return document }
            try await Task.sleep(for:.seconds(1));document=try await Self.document(web)
        }
        return document
    }
    static func document(_ web:WKWebView) async throws->SchoolDocument{
        guard let url=web.url,SchoolURLPolicy.allows(url) else{throw SchoolFailure.structure}
        // Only rendered text/links and boolean field presence; never input values or passwords.
        let script = #"""
        (()=>{
          let seen=0;const base=location.origin,prefix=(location.pathname.match(/^\/(?:https|http)(?:-[0-9]+)?\/[0-9a-f]{32,256}\//)||[])[0];
          function scan(w,depth){
            if(depth>6||++seen>60)return null;
            try{
              if(w.location.origin!==base || (prefix && !w.location.pathname.startsWith(prefix)))return null;
              const d=w.document;
              const tables=Array.from(d.querySelectorAll('table')).map(t=>Array.from(t.querySelectorAll('tr')).filter(r=>r.closest('table')===t).map(r=>Array.from(r.children).filter(c=>['TD','TH'].includes(c.tagName)).flatMap(c=>{
                const value=c.innerText.trim();const span=Number(c.getAttribute('colspan')||1);
                return !value && span>1 && span<40 ? Array(span).fill('') : [value];
              })));
              const rowspans=Array.from(d.querySelectorAll('table')).map(t=>Array.from(t.querySelectorAll('tr')).filter(r=>r.closest('table')===t).map(r=>Array.from(r.children).some(c=>Number(c.getAttribute('rowspan')||1)>1)));
              const blocks=Array.from(d.querySelectorAll('td,th,p,div,span,font')).filter(e=>!Array.from(e.children).some(c=>['TABLE','DIV','P'].includes(c.tagName))).map(e=>(e.innerText||'').trim()).filter(Boolean);
              const frames=[];for(let i=0;i<w.frames.length;i++){const frame=scan(w.frames[i],depth+1);if(frame)frames.push(frame)}
              return {url:w.location.href,hasAuthenticationControls:Array.from(d.querySelectorAll('input:not([type=hidden]),button,[role=button],canvas,iframe,img[alt*=码]')).some(e=>e.getClientRects().length>0),text:d.body?.innerText||'',authenticationRequired:!!d.querySelector('input[type=password],input[name=hour_key]'),redirected:!!d.querySelector('meta[http-equiv=refresh]'),academicUnifiedLogin:Array.from(d.querySelectorAll('a,button,input[type=button]')).some(e=>[e.getAttribute('href'),e.getAttribute('onclick')].some(v=>v&&v.includes('/jiaoshi/aspsso/caslogin.asp'))),academicLogin:!!d.querySelector('input[name=sign]')&&!!d.querySelector('input[name=hour_key]')&&!!d.querySelector('input[name=pwd]'),challengeRequired:Array.from(d.querySelectorAll('input:not([type=hidden])')).some(e=>/captcha|verifycode|checkcode|vcode|one-time-code|验证码/i.test([e.name,e.id,e.autocomplete,e.placeholder].join(' '))),tables,rowspans,blocks,links:Array.from(d.querySelectorAll('a[href]')).map(a=>({label:a.innerText,href:a.href})),frames};
            }catch(_){return null}
          }
          return JSON.stringify(scan(window,0));
        })()
        """#
        guard let text=try await web.evaluateJavaScript(script) as? String,let data=text.data(using:.utf8),data.count<4_000_000,web.url==url else{throw SchoolFailure.structure}
        return try JSONDecoder().decode(SchoolDocument.self,from:data)
    }
}

@MainActor private final class SchoolCookieObserver:NSObject,WKHTTPCookieStoreObserver {
    let changed:@MainActor ()->Void
    init(_ changed:@escaping @MainActor ()->Void){self.changed=changed}
    nonisolated func cookiesDidChange(in cookieStore:WKHTTPCookieStore){Task{@MainActor [weak self] in self?.changed()}}
}
