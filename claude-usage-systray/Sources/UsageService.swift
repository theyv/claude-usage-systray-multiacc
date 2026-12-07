import AppKit
import Foundation
import Security
import CryptoKit
import WebKit

private let accountTokenService = "Claude Usage Systray OAuth"
private let webSessionService = "Claude Usage Systray Web Session"

final class WebSessionFileStore {
    static let shared = WebSessionFileStore()

    private let fileURL: URL
    private let lock = NSLock()
    private var cachedSessions: [String: String]?
    private var legacyMigrationAttempts: Set<String> = []

    init(fileURL: URL? = nil) {
        self.fileURL = fileURL ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/ClaudeUsageSystray", isDirectory: true)
            .appendingPathComponent("web-sessions.json")
    }

    func sessionKey(for accountID: UUID) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        return try loadUnlocked()[accountID.uuidString]
    }

    func save(_ sessionKey: String, for accountID: UUID) throws {
        lock.lock()
        defer { lock.unlock() }
        var sessions = try loadUnlocked()
        sessions[accountID.uuidString] = sessionKey
        try persistUnlocked(sessions)
    }

    func delete(for accountID: UUID) {
        lock.lock()
        defer { lock.unlock() }
        guard var sessions = try? loadUnlocked() else { return }
        sessions[accountID.uuidString] = nil
        try? persistUnlocked(sessions)
    }

    func beginLegacyMigration(for accountID: UUID) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return legacyMigrationAttempts.insert(accountID.uuidString).inserted
    }

    private func loadUnlocked() throws -> [String: String] {
        if let cachedSessions { return cachedSessions }
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            cachedSessions = [:]
            return [:]
        }
        let sessions = try JSONDecoder().decode([String: String].self, from: Data(contentsOf: fileURL))
        cachedSessions = sessions
        return sessions
    }

    private func persistUnlocked(_ sessions: [String: String]) throws {
        let directory = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(sessions).write(to: fileURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
        cachedSessions = sessions
    }
}

private enum UsageAPIError: LocalizedError {
    case rateLimited
    case httpStatus(Int)

    var errorDescription: String? {
        switch self {
        case .rateLimited:
            return "Rate limited — retrying in about 10 minutes"
        case .httpStatus(let status):
            return "Could not fetch usage (HTTP \(status))."
        }
    }
}

func saveAccountToken(_ token: String, for accountID: UUID) throws {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: accountTokenService,
        kSecAttrAccount as String: accountID.uuidString
    ]
    SecItemDelete(query as CFDictionary)
    var item = query
    item[kSecValueData as String] = Data(token.utf8)
    let status = SecItemAdd(item as CFDictionary, nil)
    guard status == errSecSuccess else { throw KeychainError(status: status) }
}

func readAccountToken(for accountID: UUID) throws -> String {
    try readKeychainToken(service: accountTokenService, account: accountID.uuidString)
}

func saveWebSessionKey(_ sessionKey: String, for accountID: UUID) throws {
    try WebSessionFileStore.shared.save(sessionKey, for: accountID)
}

func readWebSessionKey(for accountID: UUID) throws -> String {
    if let sessionKey = try WebSessionFileStore.shared.sessionKey(for: accountID) {
        return sessionKey
    }

    // Migrate existing installs once. A failed Keychain read is remembered for
    // this process so a denied prompt cannot reappear on every refresh.
    guard WebSessionFileStore.shared.beginLegacyMigration(for: accountID) else {
        throw KeychainError(status: errSecItemNotFound)
    }
    let sessionKey = try readKeychainToken(service: webSessionService, account: accountID.uuidString)
    try WebSessionFileStore.shared.save(sessionKey, for: accountID)
    return sessionKey
}

func deleteWebSessionKey(for accountID: UUID) {
    WebSessionFileStore.shared.delete(for: accountID)
    SecItemDelete([
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: webSessionService,
        kSecAttrAccount as String: accountID.uuidString
    ] as CFDictionary)
}

private func readKeychainToken(service: String, account: String? = nil) throws -> String {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: service,
        kSecReturnData as String: true,
        kSecMatchLimit as String: kSecMatchLimitOne
    ]
    var completeQuery = query
    if let account { completeQuery[kSecAttrAccount as String] = account }
    var result: AnyObject?
    let status = SecItemCopyMatching(completeQuery as CFDictionary, &result)
    guard status == errSecSuccess, let data = result as? Data, let token = String(data: data, encoding: .utf8) else { throw KeychainError(status: status) }
    return token
}

private struct CCSCredentials: Decodable {
    let claudeAiOauth: OAuth
    struct OAuth: Decodable { let accessToken: String }
}

func readToken(for account: ClaudeAccount) throws -> String {
    if let path = account.ccsCredentialsPath {
        if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
           let credentials = try? JSONDecoder().decode(CCSCredentials.self, from: data) {
            return credentials.claudeAiOauth.accessToken
        }
        return try readCCSKeychainToken(profileDirectory: URL(fileURLWithPath: path).deletingLastPathComponent().path)
    }
    return try readAccountToken(for: account.id)
}

/// Claude Code derives a separate macOS Keychain service for every
/// CLAUDE_CONFIG_DIR: `Claude Code-credentials-<first 8 SHA-256 chars>`.
/// CCS profiles are exactly such isolated configuration directories.
private func readCCSKeychainToken(profileDirectory: String) throws -> String {
    let digest = SHA256.hash(data: Data(profileDirectory.utf8))
    let suffix = digest.prefix(4).map { String(format: "%02x", $0) }.joined()
    let service = "Claude Code-credentials-\(suffix)"
    return try decodeOAuthToken(readKeychainTokenUsingSecurityCLI(service: service))
}

private func decodeOAuthToken(_ payload: String) throws -> String {
    guard let data = payload.data(using: .utf8) else { throw KeychainError(status: errSecDecode) }
    return try JSONDecoder().decode(CCSCredentials.self, from: data).claudeAiOauth.accessToken
}

private func readKeychainTokenUsingSecurityCLI(service: String) throws -> String {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
    let loginKeychain = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Keychains/login.keychain-db").path
    process.arguments = ["find-generic-password", "-s", service, "-w", loginKeychain]
    process.environment = ["HOME": FileManager.default.homeDirectoryForCurrentUser.path, "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
    let output = Pipe()
    process.standardOutput = output
    process.standardError = FileHandle.nullDevice
    try process.run()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw NSError(domain: "CCSKeychain", code: Int(process.terminationStatus), userInfo: [NSLocalizedDescriptionKey: "Could not read this CCS profile from Keychain."])
    }
    return String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
}

func deleteAccountToken(for accountID: UUID) {
    SecItemDelete([kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: accountTokenService, kSecAttrAccount as String: accountID.uuidString] as CFDictionary)
}

private struct KeychainError: LocalizedError {
    let status: OSStatus
    var errorDescription: String? { "Could not access the account token in Keychain (status \(status))." }
}

struct OAuthUsageResponse: Decodable {
    let fiveHour: APIUsagePeriod?
    let sevenDay: APIUsagePeriod?
    let sevenDaySonnet: APIUsagePeriod?
    let limits: [ScopedLimit]?

    enum CodingKeys: String, CodingKey {
        case fiveHour = "five_hour", sevenDay = "seven_day", sevenDaySonnet = "seven_day_sonnet", limits
    }

    struct APIUsagePeriod: Decodable {
        let utilization: Double
        let resetsAt: String?
        enum CodingKeys: String, CodingKey { case utilization; case resetsAt = "resets_at" }
        var asUsagePeriod: UsagePeriod { UsagePeriod(utilization: Int(utilization), resetsAt: resetsAt.flatMap(parseISO8601)) }
        var resetsAtDate: Date? { resetsAt.flatMap(parseISO8601) }
    }

    struct ScopedLimit: Decodable {
        let kind: String?
        let percent: Double?
        let resetsAt: String?
        let scope: Scope?
        enum CodingKeys: String, CodingKey { case kind, percent, scope; case resetsAt = "resets_at" }
        struct Scope: Decodable { let model: Model?; struct Model: Decodable { let displayName: String?; enum CodingKeys: String, CodingKey { case displayName = "display_name" } } }
    }

    var fable: UsagePeriod? {
        guard let limit = limits?.first(where: { $0.kind == "weekly_scoped" && $0.scope?.model?.displayName?.localizedCaseInsensitiveContains("fable") == true }), let percent = limit.percent else { return nil }
        return UsagePeriod(utilization: Int(percent), resetsAt: limit.resetsAt.flatMap(parseISO8601))
    }
}

private func parseISO8601(_ value: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return formatter.date(from: value) ?? ISO8601DateFormatter().date(from: value)
}

private func claudeWebAccountEmail(from text: String) -> String? {
    struct AccountResponse: Decodable {
        let emailAddress: String?
        enum CodingKeys: String, CodingKey { case emailAddress = "email_address" }
    }

    guard let data = text.data(using: .utf8),
          let response = try? JSONDecoder().decode(AccountResponse.self, from: data),
          let normalizedEmail = response.emailAddress?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased(),
          !normalizedEmail.isEmpty else {
        return nil
    }
    return normalizedEmail
}

func claudeWebAccountFingerprint(from text: String) -> String? {
    guard let email = claudeWebAccountEmail(from: text) else { return nil }
    return SHA256.hash(data: Data(email.utf8))
        .map { String(format: "%02x", $0) }
        .joined()
}

/// A display-only hint (`p***@example.com`) so a person can confirm which
/// Claude.ai account a login window reached. Deliberately lossy, shown once in
/// that window, and never persisted or written to a log.
func claudeWebAccountMaskedEmail(from text: String) -> String? {
    guard let email = claudeWebAccountEmail(from: text),
          let separator = email.firstIndex(of: "@"),
          separator != email.startIndex else { return nil }
    let domain = email[email.index(after: separator)...]
    guard !domain.isEmpty else { return nil }
    return "\(email[email.startIndex])***@\(domain)"
}

/// Admits one usage refresh at a time without letting a refresh that hangs
/// block every later one: after `stallLimit` a new refresh may replace it, and
/// the replaced refresh can no longer publish its results.
struct UsageRefreshGate {
    let stallLimit: TimeInterval
    private(set) var currentRefresh: (id: Int, startedAt: Date)?
    private var lastRefreshID = 0

    init(stallLimit: TimeInterval) { self.stallLimit = stallLimit }

    var isRefreshing: Bool { currentRefresh != nil }

    /// Returns the new refresh's ID, or nil while a healthy refresh is running.
    mutating func begin(at now: Date) -> Int? {
        if let currentRefresh, now.timeIntervalSince(currentRefresh.startedAt) < stallLimit {
            return nil
        }
        lastRefreshID += 1
        currentRefresh = (lastRefreshID, now)
        return lastRefreshID
    }

    /// True when `refreshID` is still the current refresh and may publish.
    mutating func end(_ refreshID: Int) -> Bool {
        guard currentRefresh?.id == refreshID else { return false }
        currentRefresh = nil
        return true
    }
}

final class UsageService: ObservableObject {
    static let shared = UsageService()
    @Published private(set) var accountUsages: [AccountUsage] = []
    @Published private(set) var isLoading = false

    private var refreshTimer: Timer?
    private let normalInterval: TimeInterval = 3 * 60
    /// The network is rarely back the instant the Mac wakes.
    private let refreshDelayAfterWake: TimeInterval = 10
    private var powerObservers: [NSObjectProtocol] = []
    private var pendingWakeRefresh: DispatchWorkItem?
    /// Set from sleep until a full wake. A DarkWake (Power Nap, network or
    /// Bluetooth wakes while the lid is shut) posts no wake notification, so
    /// this stays set through it and the timer does not refresh.
    private var isSystemAsleep = false
    /// Nobody can see the menu bar while the displays are off.
    private var areScreensAsleep = false
    private var isPausedForSleep: Bool { isSystemAsleep || areScreensAsleep }
    // Wall-clock based on purpose: a refresh started in a brief DarkWake and
    // frozen by sleep counts as stalled once the Mac is awake again.
    private var refreshGate = UsageRefreshGate(stallLimit: 5 * 60)
    /// A refresh asked for while another was running; it runs right after.
    private var isRefreshQueued = false
    private let rateLimitInterval: TimeInterval = 10 * 60
    private static let snapshotCacheKey = "ClaudeUsageCachedSnapshots"
    private var rateLimitRetryAfter: [UUID: Date] = [:]
    private var cachedTokens: [UUID: String] = [:]
    private var cachedSnapshots: [UUID: UsageSnapshot]
    var urlSession: URLSession = .shared

    private init() {
        cachedSnapshots = UsageService.loadCachedSnapshots()
    }

    static func loadCachedSnapshots() -> [UUID: UsageSnapshot] {
        (UserDefaults.standard.data(forKey: snapshotCacheKey))
            .flatMap { try? JSONDecoder().decode([UUID: UsageSnapshot].self, from: $0) } ?? [:]
    }

    var bestAccount: AccountUsage? {
        accountUsages
            .filter { $0.hasUsageData }
            .max { $0.availableCapacity < $1.availableCapacity }
    }

    func startPolling(accounts: [ClaudeAccount]) {
        fetchUsage(accounts: accounts)
        scheduleTimer()
        observeSleepAndWake()
    }

    func stopPolling() {
        refreshTimer?.invalidate()
        refreshTimer = nil
        pendingWakeRefresh?.cancel()
        pendingWakeRefresh = nil
        powerObservers.forEach(NSWorkspace.shared.notificationCenter.removeObserver)
        powerObservers = []
    }

    /// Usage only matters while someone can look at it: no refreshes while the
    /// Mac sleeps or its displays are off, and one soon after they come back
    /// instead of showing pre-sleep numbers until the next timer tick.
    private func observeSleepAndWake() {
        guard powerObservers.isEmpty else { return }
        let center = NSWorkspace.shared.notificationCenter
        func observe(_ name: Notification.Name, _ handler: @escaping (UsageService) -> Void) {
            powerObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                if let self { handler(self) }
            })
        }
        observe(NSWorkspace.willSleepNotification) { $0.isSystemAsleep = true; $0.pendingWakeRefresh?.cancel() }
        observe(NSWorkspace.screensDidSleepNotification) { $0.areScreensAsleep = true; $0.pendingWakeRefresh?.cancel() }
        observe(NSWorkspace.didWakeNotification) { $0.isSystemAsleep = false; $0.refreshSoonAfterWake() }
        observe(NSWorkspace.screensDidWakeNotification) { $0.areScreensAsleep = false; $0.refreshSoonAfterWake() }
    }

    /// A wake posts both the system and the display notification; one refresh
    /// covers both.
    private func refreshSoonAfterWake() {
        guard !isPausedForSleep else { return }
        pendingWakeRefresh?.cancel()
        let refresh = DispatchWorkItem { [weak self] in
            guard let self, self.refreshTimer != nil, !self.isPausedForSleep else { return }
            self.fetchUsage(accounts: SettingsManager.shared.accounts)
            self.scheduleTimer()
        }
        pendingWakeRefresh = refresh
        DispatchQueue.main.asyncAfter(deadline: .now() + refreshDelayAfterWake, execute: refresh)
    }
    func clearRateLimit(for accountID: UUID) { rateLimitRetryAfter[accountID] = nil }

    private func scheduleTimer() {
        refreshTimer?.invalidate()
        refreshTimer = Timer.scheduledTimer(withTimeInterval: normalInterval, repeats: true) { [weak self] _ in
            guard let self, !self.isPausedForSleep else { return }
            self.fetchUsage(accounts: SettingsManager.shared.accounts)
        }
    }

    func fetchUsage(accounts: [ClaudeAccount]) {
        guard let refreshID = refreshGate.begin(at: Date()) else {
            isRefreshQueued = true
            return
        }
        isRefreshQueued = false
        isLoading = true
        let previousSnapshots = Dictionary(uniqueKeysWithValues: accountUsages.map { ($0.id, $0.snapshot) })
        let currentRateLimitRetryAfter = rateLimitRetryAfter
        Task {
            var results: [AccountUsage] = []
            var nextRateLimitRetryAfter = currentRateLimitRetryAfter
            for account in accounts {
                let inMemorySnapshot = previousSnapshots[account.id]
                let lastKnownSnapshot: UsageSnapshot?
                if let inMemorySnapshot,
                   inMemorySnapshot.fiveHour.resetsAt != nil || inMemorySnapshot.sevenDay.resetsAt != nil {
                    lastKnownSnapshot = inMemorySnapshot
                } else {
                    lastKnownSnapshot = cachedSnapshots[account.id]
                }

                if let retryAfter = nextRateLimitRetryAfter[account.id], retryAfter > Date() {
                    results.append(staleUsage(for: account, previous: lastKnownSnapshot, error: UsageAPIError.rateLimited.localizedDescription))
                    continue
                }

                if let fingerprint = account.webAccountFingerprint,
                   let canonicalAccount = accounts.first(where: {
                       $0.webAccountFingerprint == fingerprint
                   }),
                   canonicalAccount.id != account.id {
                    results.append(staleUsage(
                        for: account,
                        previous: lastKnownSnapshot,
                        error: WebUsageError.duplicateLogin(canonicalAccount.name).localizedDescription
                    ))
                    continue
                }

                let result = await fetchUsage(for: account, previous: lastKnownSnapshot)
                results.append(result)
                if result.error == UsageAPIError.rateLimited.localizedDescription {
                    nextRateLimitRetryAfter[account.id] = Date().addingTimeInterval(rateLimitInterval)
                } else {
                    nextRateLimitRetryAfter[account.id] = nil
                }
                // Keep requests gentle without letting one account's 429 hide
                // the state of every other account.
                try? await Task.sleep(nanoseconds: 750_000_000)
            }
            await MainActor.run {
                // A refresh that stalled and was replaced must not overwrite
                // the newer results or clear the newer refresh's state.
                guard self.refreshGate.end(refreshID) else { return }
                self.accountUsages = results
                for result in results where result.error == nil && result.hasUsageData {
                    self.cachedSnapshots[result.id] = result.snapshot
                }
                let configuredIDs = Set(accounts.map(\.id))
                self.cachedSnapshots = self.cachedSnapshots.filter { configuredIDs.contains($0.key) }
                if let encoded = try? JSONEncoder().encode(self.cachedSnapshots) {
                    UserDefaults.standard.set(encoded, forKey: Self.snapshotCacheKey)
                }
                self.rateLimitRetryAfter = nextRateLimitRetryAfter
                self.isLoading = false
                if self.isRefreshQueued {
                    self.fetchUsage(accounts: SettingsManager.shared.accounts)
                }
            }
        }
    }

    private func fetchUsage(for account: ClaudeAccount, previous: UsageSnapshot?) async -> AccountUsage {
        do {
            let response: OAuthUsageResponse
            if let organizationID = account.webOrganizationID {
                let webResult = try await WebUsageFetcher.shared.fetchUsage(
                    accountID: account.id,
                    sessionKey: readWebSessionKey(for: account.id),
                    organizationID: organizationID
                )
                response = webResult.usage
                // The refresh runs in this account's own browser profile, so the
                // identity it reports is authoritative — but it must not land on
                // a profile that another login already owns.
                if let fingerprint = webResult.accountFingerprint {
                    let conflict = await MainActor.run {
                        SettingsManager.shared.claimWebAccountIdentity(fingerprint, for: account.id)
                    }
                    if let conflict { throw WebUsageError.duplicateLogin(conflict) }
                }
            } else {
                response = try await fetchOAuthUsage(accessToken: try accessToken(for: account))
            }
            return AccountUsage(account: account, snapshot: UsageSnapshot(fiveHour: response.fiveHour?.asUsagePeriod ?? UsageSnapshot.placeholder.fiveHour, sevenDay: response.sevenDay?.asUsagePeriod ?? UsageSnapshot.placeholder.sevenDay, fable: response.fable ?? response.sevenDaySonnet?.asUsagePeriod, lastUpdated: Date()), error: nil, isStale: false)
        } catch {
            // Claude Code refreshes expired tokens on disk; read it again next time.
            if case UsageAPIError.httpStatus(401) = error { cachedTokens[account.id] = nil }
            return staleUsage(for: account, previous: previous, error: error.localizedDescription)
        }
    }

    private func accessToken(for account: ClaudeAccount) throws -> String {
        if let cachedToken = cachedTokens[account.id] { return cachedToken }
        let token = try readToken(for: account)
        cachedTokens[account.id] = token
        return token
    }

    private func staleUsage(for account: ClaudeAccount, previous: UsageSnapshot?, error: String) -> AccountUsage {
        if let previous, previous.fiveHour.resetsAt != nil || previous.sevenDay.resetsAt != nil {
            return AccountUsage(account: account, snapshot: previous, error: error, isStale: true)
        }
        return AccountUsage(account: account, snapshot: .placeholder, error: error, isStale: false)
    }

    func fetchOAuthUsage(accessToken: String) async throws -> OAuthUsageResponse {
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.timeoutInterval = 30
        let (data, response) = try await urlSession.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200 else {
            if http.statusCode == 429 { throw UsageAPIError.rateLimited }
            throw UsageAPIError.httpStatus(http.statusCode)
        }
        return try JSONDecoder().decode(OAuthUsageResponse.self, from: data)
    }
}

private enum WebUsageError: LocalizedError {
    case busy
    case invalidResponse
    case sessionExpired
    case duplicateLogin(String)
    case httpStatus(Int)
    case timedOut
    case webContentTerminated

    var errorDescription: String? {
        switch self {
        case .busy:
            return "A web usage refresh is already running."
        case .timedOut:
            return "Claude.ai did not answer in time — retrying shortly."
        case .webContentTerminated:
            return "The Claude.ai page stopped — retrying shortly."
        case .invalidResponse:
            return "Claude.ai returned an unexpected response."
        case .sessionExpired:
            return "Claude.ai session expired — reconnect this account in Settings."
        case .duplicateLogin(let accountName):
            return "Same Claude.ai login as \(accountName) — reconnect this profile."
        case .httpStatus(let status):
            return "Could not fetch Claude.ai usage (HTTP \(status))."
        }
    }
}

/// Loads the same claude.ai organization usage page as the Windows widget.
/// A real WebKit page is used so Cloudflare sees a browser session rather than
/// a bare API client.
private struct WebUsageFetchResult {
    let usage: OAuthUsageResponse
    let accountFingerprint: String?
}

@MainActor
private final class WebUsageFetcher: NSObject, WKNavigationDelegate {
    static let shared = WebUsageFetcher()

    /// The longest one account's refresh may take. Without it, a navigation
    /// that never reports back (the Mac slept mid-load, the network vanished,
    /// macOS killed the page's process) left `isFetching` set forever, and every
    /// later refresh of every account failed or never started until a relaunch.
    static let fetchTimeout: Duration = .seconds(45)

    private var continuation: CheckedContinuation<WebUsageFetchResult, Error>?
    private var webView: WKWebView?
    private var isFetching = false
    /// Identifies the fetch in flight, so a callback that arrives after its
    /// fetch already ended cannot finish the next one.
    private var currentFetchID: UUID?

    /// Refreshes one account inside that account's own browser profile. Nothing
    /// is read from or written to a store shared with another account, and the
    /// only claude.ai session cookie present is this account's.
    func fetchUsage(
        accountID: UUID,
        sessionKey: String,
        organizationID: String
    ) async throws -> WebUsageFetchResult {
        guard !isFetching else { throw WebUsageError.busy }
        isFetching = true

        guard let url = URL(string: "https://claude.ai/api/organizations/\(organizationID)/usage") else {
            isFetching = false
            throw WebUsageError.invalidResponse
        }

        let dataStore = ClaudeWebProfileStore.store(for: accountID)
        do {
            try await ClaudeWebProfileStore.installOnlySessionCookie(sessionKey, in: dataStore)
        } catch {
            isFetching = false
            throw error
        }

        let fetchID = UUID()
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            self.currentFetchID = fetchID

            Task { @MainActor [weak self] in
                // `Task.sleep(for:)` runs on the continuous clock, so time spent
                // asleep counts and the timeout fires soon after a wake.
                try? await Task.sleep(for: Self.fetchTimeout)
                self?.finish(.failure(WebUsageError.timedOut), fetchID: fetchID)
            }

            let configuration = WKWebViewConfiguration()
            configuration.websiteDataStore = dataStore
            let webView = WKWebView(frame: .zero, configuration: configuration)
            webView.navigationDelegate = self
            webView.customUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
            self.webView = webView
            webView.load(URLRequest(url: url))
        }
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationResponse: WKNavigationResponse,
        decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void
    ) {
        guard webView === self.webView else {
            decisionHandler(.cancel)
            return
        }
        if let response = navigationResponse.response as? HTTPURLResponse, response.statusCode != 200 {
            decisionHandler(.cancel)
            guard let fetchID = currentFetchID else { return }
            if response.statusCode == 401 || response.statusCode == 403 {
                finish(.failure(WebUsageError.sessionExpired), fetchID: fetchID)
            } else if response.statusCode == 429 {
                finish(.failure(UsageAPIError.rateLimited), fetchID: fetchID)
            } else {
                finish(.failure(WebUsageError.httpStatus(response.statusCode)), fetchID: fetchID)
            }
            return
        }
        decisionHandler(.allow)
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard webView === self.webView, let fetchID = currentFetchID else { return }
        webView.evaluateJavaScript("document.body.innerText || document.body.textContent") { result, error in
            if let error {
                self.finish(.failure(error), fetchID: fetchID)
                return
            }
            guard let text = result as? String, let data = text.data(using: .utf8) else {
                self.finish(.failure(WebUsageError.invalidResponse), fetchID: fetchID)
                return
            }
            guard let usage = try? JSONDecoder().decode(OAuthUsageResponse.self, from: data) else {
                self.finish(.failure(WebUsageError.invalidResponse), fetchID: fetchID)
                return
            }

            Task { @MainActor in
                let accountFingerprint = await self.fetchAccountFingerprint(in: webView)
                self.finish(.success(WebUsageFetchResult(
                    usage: usage,
                    accountFingerprint: accountFingerprint
                )), fetchID: fetchID)
            }
        }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView, let fetchID = currentFetchID else { return }
        finish(.failure(error), fetchID: fetchID)
    }

    /// A load that fails before any response arrives — no network right after
    /// a wake, DNS not ready yet — is reported here, not in `didFail`.
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard webView === self.webView, let fetchID = currentFetchID else { return }
        finish(.failure(error), fetchID: fetchID)
    }

    /// macOS may kill an idle page's process, for example during a long sleep.
    /// No other callback follows, so this fetch has to end here.
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        guard webView === self.webView, let fetchID = currentFetchID else { return }
        finish(.failure(WebUsageError.webContentTerminated), fetchID: fetchID)
    }

    private func fetchAccountFingerprint(in webView: WKWebView) async -> String? {
        guard let result = try? await webView.callAsyncJavaScript(
            """
            const response = await fetch("https://claude.ai/api/account", {
                credentials: "include",
                headers: { "Accept": "application/json" }
            });
            return JSON.stringify({
                status: response.status,
                body: await response.text()
            });
            """,
            arguments: [:],
            in: nil,
            contentWorld: .page
        ),
        let payload = result as? String,
        let payloadData = payload.data(using: .utf8),
        let envelope = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
        (envelope["status"] as? NSNumber)?.intValue == 200,
        let body = envelope["body"] as? String else {
            return nil
        }
        return claudeWebAccountFingerprint(from: body)
    }

    private func finish(_ result: Result<WebUsageFetchResult, Error>, fetchID: UUID) {
        guard fetchID == currentFetchID, let continuation else { return }
        self.continuation = nil
        currentFetchID = nil
        isFetching = false
        webView?.navigationDelegate = nil
        webView?.stopLoading()
        webView = nil
        continuation.resume(with: result)
    }
}
