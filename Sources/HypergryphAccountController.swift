import AppKit

/// One retained owner for both regions. The HUD's existing visible clock calls
/// tick; this service has no observer loop or hidden refresh worker. Its one
/// timer runs only during OEM's Follow window (`positionLinger`): for at most
/// 5 minutes after OEM stops showing with Follow on, it paces the live
/// location reads that the HUD's clock paces while OEM shows.
final class HypergryphAccountController {
    /// Application policy, not a claimed provider limit. Visible HUD ticks
    /// project recovery locally between ten-minute network samples.
    static let automaticRefreshInterval: TimeInterval = 600
    /// OEM's live location (D5): read every 2 s, every 5 s while the player
    /// is not in the game or after a failed read, and stopped after 5
    /// failures in a row until OEM opens again. Application policy, paced by
    /// the HUD's clock while OEM shows, else by the Follow window's own timer
    /// (`positionLinger`); a due time within half a tick counts as reached,
    /// so the 1 s clock's jitter cannot stretch 2 s into 3 s.
    static let positionInterval: TimeInterval = 2
    static let offlinePositionInterval: TimeInterval = 5
    static let positionFailureLimit = 5
    /// OEM's Follow window: while Follow is on, the reads go on for this long
    /// after OEM stops showing (the HUD's close, another module), at the
    /// same cadence and failure stop, on this controller's own timer, and
    /// the last reading is kept, so OEM showing again within it has the
    /// player at once. Wall-clock time: a Mac that slept past it ends it on wake.
    static let positionLinger: TimeInterval = 300
    private static let positionTickSlack: TimeInterval = 0.5
    struct RegionRecord: Codable {
        var linked = false
        var requiresReconnect = false
        var roles: [HypergryphRole] = []
        var selectedRoleID: String?
        var snapshots: [String: HypergryphProfileSnapshot] = [:]
        var bindingsAt: Date?
    }
    struct Cache: Codable {
        var version = 1
        var region: HypergryphAccountRegion = .mainland
        var header = "endfield"
        var syncProfile = false
        var syncAvatar = false
        var records: [String: RegionRecord] = [:]
        /// Personal-card fields the sync leaves alone (Account field chips);
        /// absent in older caches, where every field syncs.
        var unsyncedFields: [String]? = nil

        /// v1.2.0 reads this file too and syncs every field of an enabled sync.
        /// While fields are left out, the file tells it "off" (so it cannot
        /// overwrite them) and keeps the real switch in `partialSyncProfile`.
        /// v1.2.0 drops both newer keys when it saves, leaving its own choice.
        private enum CodingKeys: String, CodingKey {
            case version, region, header, syncProfile, syncAvatar, records, unsyncedFields, partialSyncProfile
        }
        private var excludesFields: Bool { unsyncedFields?.isEmpty == false }
        init() {}
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            version = try values.decode(Int.self, forKey: .version)
            region = try values.decode(HypergryphAccountRegion.self, forKey: .region)
            header = try values.decode(String.self, forKey: .header)
            syncProfile = try values.decode(Bool.self, forKey: .syncProfile)
            syncAvatar = try values.decode(Bool.self, forKey: .syncAvatar)
            records = try values.decode([String: RegionRecord].self, forKey: .records)
            unsyncedFields = try values.decodeIfPresent([String].self, forKey: .unsyncedFields)
            if excludesFields, try values.decodeIfPresent(Bool.self, forKey: .partialSyncProfile) == true { syncProfile = true }
        }
        func encode(to encoder: Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            let partial = syncProfile && excludesFields
            try values.encode(version, forKey: .version)
            try values.encode(region, forKey: .region)
            try values.encode(header, forKey: .header)
            try values.encode(syncProfile && !partial, forKey: .syncProfile)
            try values.encode(syncAvatar, forKey: .syncAvatar)
            try values.encode(records, forKey: .records)
            try values.encodeIfPresent(unsyncedFields, forKey: .unsyncedFields)
            if partial { try values.encode(true, forKey: .partialSyncProfile) }
        }
    }
    var onEvent: ((String) -> Void)?
    private var manualRefreshPending = false
    private(set) var cache: Cache
    private let fileURL: URL?
    /// A rejected existing cache may belong to a newer app or be recoverable.
    /// Continue in memory without replacing those original bytes.
    private let cacheWritesAllowed: Bool
    private let api: HypergryphAccountServing
    private let vault: HypergryphAccountCredentialVault
    private weak var profile: UserProfileStore?
    private let vaultQueue = DispatchQueue(label: "EndfieldHUD.account.vault", qos: .utility)
    private var credentials: [HypergryphAccountRegion: HypergryphCredentials] = [:]
    private var credentialDates: [HypergryphAccountRegion: Date] = [:]
    private var request: HypergryphAccountRequest?
    private var generation = 0
    // User account mutations outlive a presentation generation. Closing the HUD
    // may cancel reads, but cannot undo an already-requested Keychain mutation.
    private var accountRevisions: [HypergryphAccountRegion: Int] = [:]
    private var pendingDisconnects: [HypergryphAccountRegion: Int] = [:]
    private var pendingCredentialCommits = 0
    private var busy = false
    private var visible = false
    private var moduleVisible = false
    private var nextRefreshDates: [HypergryphAccountRegion: Date] = [:]
    private var lastAttemptDates: [HypergryphAccountRegion: Date] = [:]
    private var failureCounts: [HypergryphAccountRegion: Int] = [:]
    private var nextRefresh: Date {
        get { nextRefreshDates[region] ?? .distantPast }
        set { nextRefreshDates[region] = newValue }
    }
    private var lastAttempt: Date {
        get { lastAttemptDates[region] ?? .distantPast }
        set { lastAttemptDates[region] = newValue }
    }
    private var failures: Int {
        get { failureCounts[region] ?? 0 }
        set { failureCounts[region] = newValue }
    }
    private var statusMessage = ""
    private var observers: [UUID: () -> Void] = [:]
    private var login: HypergryphAccountLogin?
    private var avatar: HypergryphAvatarLoader?
    private var avatarURL: URL?
    private var profileObserver: UUID?
    private var knownAvatarFilename: String?
    private var applyingGameAvatar = false
    private var now: () -> Date
    // OEM's live location slot: its own request, generation and observers.
    // A reading never calls changed(), so the Account page, the gauge and the
    // busy/refreshing state stay untouched. Readings live in memory only.
    private var oemVisible = false
    private var recording = false
    /// OEM's Follow is on (the page's): only then does a Follow window open.
    private var followsPosition = false
    /// The Follow window while it runs: when it ends and the role it reads,
    /// and its timer (one at a time, due at the next read or the end).
    private var positionWindow: (end: Date, roleID: String)?
    private var positionTimer: WorkModeTimer?
    private let schedule: WorkModeController.ScheduleTimer
    private var livePositionRoleIDs = Set<String>()
    private var positionRequest: HypergryphAccountRequest?
    private var positionGeneration = 0
    private var positionPending = false
    private var positionRoleID: String?
    private var nextPosition = Date.distantPast
    private var positionFailures = 0
    private var positionObservers: [UUID: () -> Void] = [:]
    /// The OEM role's last live location; nil while none is read or shown.
    private(set) var mapPosition: HypergryphMapPosition?
    var isPresentingLogin: Bool { login?.isPresenting == true }
    var isPresentingAccountPanel: Bool { isPresentingLogin || pendingCredentialCommits > 0 }
    var region: HypergryphAccountRegion { cache.region }
    var record: RegionRecord { cache.records[region.rawValue] ?? RegionRecord() }
    /// 1.3.0's "hidden" header now lives in Display > HUD elements (Show
    /// Sanity, migrated once by the configuration store). The cache keeps the
    /// value for v1.2.0, which also reads it; here it reads as the default game.
    var headerMode: HUDAccountPresentation.HeaderMode {
        cache.header == Self.hiddenHeader ? .endfield : .init(rawValue: cache.header) ?? .workMode
    }
    static let hiddenHeader = "hidden"
    /// Display > HUD elements > Show Sanity. While it is off the gauge shows
    /// nothing and only the open Account module refreshes the account.
    /// Turning it on fetches the header role now, as choosing a game did.
    var showsHeaderGauge = true { didSet { if showsHeaderGauge, !oldValue { nextRefresh = .distantPast; tick() } } }
    /// The game the header gauge shows sanity for; nil while the gauge shows
    /// Work Mode time or is hidden, so a hidden gauge fetches nothing extra.
    private var headerGame: HypergryphGame? {
        guard showsHeaderGauge else { return nil }
        return headerMode == .endfield ? .endfield : headerMode == .arknights ? .arknights : nil
    }
    /// Whether the saved cache hides the header gauge (1.3.0 and earlier), read
    /// without loading the rest of the account.
    static func storedHeaderIsHidden(at url: URL?) -> Bool {
        struct Header: Decodable { let version: Int?; let header: String? }
        guard let saved = readCache(Header.self, at: url), saved.version == 1 else { return false }
        return saved.header == hiddenHeader
    }
    /// The saved cache file decoded as `type`, read only while it is at most 1 MB.
    private static func readCache<T: Decodable>(_ type: T.Type, at url: URL?) -> T? {
        guard let url, let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 1_048_576,
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }
    var gameSyncActive: Bool { cache.syncProfile && record.linked && selectedRole?.game == .endfield }
    var selectedRole: HypergryphRole? { record.roles.first { $0.id == record.selectedRoleID } }
    var selectedSnapshot: HypergryphProfileSnapshot? { record.selectedRoleID.flatMap { record.snapshots[$0] } }
    /// The role the HUD shows for `game`: the selected role when it plays that
    /// game, else the first available one.
    private func presentedRole(for game: HypergryphGame) -> HypergryphRole? {
        selectedRole?.game == game ? selectedRole : record.roles.first { $0.game == game && $0.isAvailable }
    }
    /// The Endfield role OEM shows: its live location.
    var oemRole: HypergryphRole? { presentedRole(for: .endfield) }
    /// Whether live location reads run now: OEM open in a shown HUD (or its
    /// Follow window), not recording, linked without a pending sign-in, and
    /// the OEM role sharing its location.
    var readsLivePosition: Bool { livePositionRole != nil }
    /// Whether live location reads stopped after five failures in a row; they
    /// restart when OEM or the HUD opens again, or the role changes (D5).
    var livePositionStopped: Bool { positionFailures >= Self.positionFailureLimit }
    /// The personal-card fields an enabled Endfield sync writes.
    var syncFields: Set<HUDAccountPresentation.SyncField> {
        Set(HUDAccountPresentation.SyncField.allCases).subtracting((cache.unsyncedFields ?? []).compactMap { .init(rawValue: $0) })
    }
    /// The fields the sync currently owns; the card editor locks them.
    var gameSyncedFields: Set<HUDAccountPresentation.SyncField> { gameSyncActive ? syncFields : [] }
    var hasActiveRequest: Bool { busy || pendingDisconnects[region] != nil }

    static func applicationFile() -> URL? {
        if CommandLine.arguments.contains(where: { $0 == "--ui-test" || $0.hasSuffix("smoke-test") || $0.hasPrefix("--render-") }) { return nil }
        return UserProfileStore.applicationDirectory().deletingLastPathComponent().appendingPathComponent("Account/profile-cache.json")
    }
    /// - schedule: the Follow window's timer (tests run their own).
    init(profile: UserProfileStore? = nil, fileURL: URL? = nil,
         api: HypergryphAccountServing = HypergryphAccountAPI(),
         vault: HypergryphAccountCredentialVault = HypergryphMemoryCredentialVault(), now: @escaping () -> Date = Date.init,
         schedule: @escaping WorkModeController.ScheduleTimer = WorkModeController.scheduleOnMainRunLoop) {
        self.profile = profile; self.fileURL = fileURL; self.api = api; self.vault = vault; self.now = now; self.schedule = schedule
        if let saved = Self.readCache(Cache.self, at: fileURL), saved.version == 1 {
            cache = saved; cacheWritesAllowed = true
        } else {
            cache = Cache()
            cacheWritesAllowed = fileURL.map { !FileManager.default.fileExists(atPath: $0.path)
                && (try? FileManager.default.attributesOfItem(atPath: $0.path)) == nil } ?? false
        }
        knownAvatarFilename = profile?.profile.avatarFilename
        profileObserver = profile?.observe { [weak self] in
            guard let self else { return }
            let filename = self.profile?.profile.avatarFilename
            guard filename != self.knownAvatarFilename else { return }
            self.knownAvatarFilename = filename
            if !self.applyingGameAvatar && self.cache.syncAvatar {
                self.cache.syncAvatar = false; self.avatar?.cancel(); self.avatar = nil; self.avatarURL = nil
                self.changed(save: true)
            }
        }
        // A previously enabled sync remains authoritative after an app update.
        // Reuse its cached snapshot without a startup API or credential read.
        applyProfile()
    }
    deinit {
        request?.cancel(); positionRequest?.cancel(); positionTimer?.invalidate(); avatar?.cancel()
        if let profileObserver { profile?.removeObserver(profileObserver) }
    }
    @discardableResult func observe(_ callback: @escaping () -> Void) -> UUID { let id = UUID(); observers[id] = callback; return id }
    func removeObserver(_ id: UUID) { observers.removeValue(forKey: id) }
    /// Called when `mapPosition` or `livePositionStopped` changes; never for
    /// account changes, which go to `observe`.
    @discardableResult func observePosition(_ callback: @escaping () -> Void) -> UUID {
        let id = UUID(); positionObservers[id] = callback; return id
    }
    func removePositionObserver(_ id: UUID) { positionObservers.removeValue(forKey: id) }
    private func changed(save: Bool = false) {
        if save, cacheWritesAllowed, let fileURL {
            do {
                let data = try JSONEncoder().encode(cache)
                try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: fileURL, options: [.atomic])
                try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
            } catch { statusMessage = L10n.text("Profile cache could not be saved", "无法保存账户缓存") }
        }
        Array(observers.values).forEach { $0() }
        // A sign-out, a sign-in again, a role or region change: a Follow window for another role, or none, ends.
        endPositionWindowIfDone()
    }
    func setVisible(_ value: Bool, accountModule: Bool) {
        moduleVisible = accountModule
        guard visible != value else { return }
        let wasShowing = oemShowing
        visible = value
        if !value {
            generation += 1; request?.cancel(); request = nil; avatar?.cancel(); avatar = nil
            busy = false; login?.cancel(); login = nil
        }
        oemShowingChanged(from: wasShowing)
    }
    /// Set while OEM is the open module: it allows live location reads.
    /// Turning it off ends the reads (or opens the Follow window); on again
    /// restarts them after a stop. The HUD sets it before `setVisible`, so a
    /// HUD opening on another module keeps a running window as it is.
    func setOEMVisible(_ value: Bool) {
        guard oemVisible != value else { return }
        let wasShowing = oemShowing
        oemVisible = value
        oemShowingChanged(from: wasShowing)
    }
    /// Recording mode stops live location reads and drops the last reading, so
    /// the marker hides; reads resume when recording ends (a Follow window
    /// ends for good). The app sets it whether or not a HUD is shown.
    func setRecordingMode(_ on: Bool) {
        guard recording != on else { return }
        recording = on
        if on { cancelPosition(resetFailures: false) }
    }
    /// Whether `role` shares its live location: agreed and switched on in OEM.
    /// OEM's progress file remembers that consent; this is a memory-only copy.
    func setLivePosition(role: HypergryphRole, enabled: Bool) {
        let updated = enabled ? livePositionRoleIDs.insert(role.id).inserted : livePositionRoleIDs.remove(role.id) != nil
        if updated, !enabled, positionRoleID == role.id { cancelPosition(resetFailures: true) }
        endPositionWindowIfDone()
    }
    /// OEM's Follow on or off (the page's): a Follow window opens only while
    /// it is on, and turning it off ends one at once.
    func setFollowsPosition(_ on: Bool) {
        guard followsPosition != on else { return }
        followsPosition = on
        endPositionWindowIfDone()
    }
    func tick() {
        // The HUD's clock paces OEM's reads while OEM shows; the Follow window has its own timer.
        if oemShowing { tickPosition() }
        guard visible, record.linked, !record.requiresReconnect, !busy,
              moduleVisible || headerGame != nil,
              now() >= nextRefresh else { return }
        refresh()
    }
    var presentation: HUDAccountPresentation {
        var result = HUDAccountPresentation()
        result.region = region == .mainland ? .china : .global
        result.isLinked = record.linked
        result.statusMessage = record.requiresReconnect ? L10n.text("Sign in again to continue syncing", "请重新登录以继续同步") : statusMessage
        result.status = isPresentingLogin ? .connecting : hasActiveRequest ? .refreshing : !result.statusMessage.isEmpty ? .failed : record.linked ? .connected : .disconnected
        result.roles = record.roles.map { .init(id: $0.id,
            title: ($0.game == .endfield ? "Endfield" : "Arknights") + " / " + ($0.name ?? $0.roleID), subtitle: $0.serverName ?? "") }
        result.selectedRoleID = record.selectedRoleID
        result.headerMode = headerMode; result.syncProfile = cache.syncProfile; result.syncAvatar = cache.syncAvatar
        result.syncFields = syncFields; result.needsReconnect = record.linked && record.requiresReconnect
        result.snapshot = selectedSnapshot
        result.accountName = selectedSnapshot?.name ?? selectedRole?.name ?? ""
        if let snapshot = selectedSnapshot {
            result.lastSync = L10n.text("Updated ", "更新于 ") + Self.dateFormatter.string(from: snapshot.observedAt)
        }
        return result
    }
    private static let dateFormatter: DateFormatter = { let f = DateFormatter(); f.dateFormat = "MM/dd HH:mm:ss"; return f }()
    func sanityPresentation(at date: Date? = nil) -> HypergryphSanityPresentation? {
        guard record.linked, let game = headerGame else { return nil }
        guard let role = presentedRole(for: game), let snapshot = record.snapshots[role.id] else { return nil }
        let date = date ?? now()
        return snapshot.sanityPresentation(at: date, isRefreshing: hasActiveRequest,
            refreshAvailable: visible && !busy && !record.requiresReconnect && pendingDisconnects[region] == nil
                && date.timeIntervalSince(lastAttempt) >= 5)
    }
    func gaugeValue(work: WorkModeSnapshot) -> (String, String, Bool) {
        if !showsHeaderGauge { return ("", "", false) }
        if record.linked, headerGame != nil {
            let stamina = sanityPresentation()
            let value = stamina.map { "\($0.current) / \($0.maximum)" } ?? "— / —"
            return (value, headerMode.title + ", " + L10n.text("Sanity", "理智") + " " + value, true)
        }
        let remaining = work.kind == .countdown ? max(0, Int(ceil(work.remaining / 60))) : max(0, Int(work.elapsed / 60))
        let total = max(0, Int(ceil(work.duration / 60)))
        let value = "\(remaining) / \(total)"
        return (value, L10n.text("Work Mode minutes", "工作模式分钟") + " " + value, true)
    }
    func perform(_ action: HUDAccountCanvas.Action, window: NSWindow?) {
        switch action {
        case .connect(let region): connect(region: region == .china ? .mainland : .global, window: window)
        case .refresh: refresh(manual: true)
        case .disconnect: disconnect()
        case .selectRegion(let choice):
            guard !busy else { return }; cancelRequests(); cache.region = choice == .china ? .mainland : .global
            statusMessage = ""; nextRefresh = .distantPast; avatarURL = nil; applyProfile(); onEvent?("settings"); changed(save: true); tick()
        case .selectRole(let id):
            guard record.roles.contains(where: { $0.id == id }), !busy else { return }
            cache.records[region.rawValue, default: RegionRecord()].selectedRoleID = id
            dropPositionOfAnotherRole()
            avatarURL = nil; applyProfile(); onEvent?("settings"); changed(save: true); nextRefresh = .distantPast; tick()
        case .selectHeaderMode(let mode): cache.header = mode.rawValue; onEvent?("settings"); changed(save: true); nextRefresh = .distantPast; tick()
        case .setSyncProfile(let enabled): cache.syncProfile = enabled; if enabled { applyProfile() }; onEvent?("settings"); changed(save: true)
        case .setSyncField(let field, let enabled):
            var unsynced = Set(cache.unsyncedFields ?? [])
            if enabled { unsynced.remove(field.rawValue) } else { unsynced.insert(field.rawValue) }
            cache.unsyncedFields = unsynced.isEmpty ? nil : unsynced.sorted()
            if enabled { applyProfile() }; onEvent?("settings"); changed(save: true)
        case .setSyncAvatar(let enabled): cache.syncAvatar = enabled; avatarURL = nil
            if enabled { applyAvatar() } else { avatar?.cancel(); avatar = nil }; onEvent?("settings"); changed(save: true)
        }
    }
    private func connect(region: HypergryphAccountRegion, window: NSWindow?) {
        guard !busy, !isPresentingLogin else { return }
        cancelRequests(); cache.region = region; statusMessage = ""
        let login = HypergryphAccountLogin(); self.login = login
        login.present(region: region, relativeTo: window) { [weak self, weak window] result in
            guard let self else { return }; self.login = nil
            // The login owns its separate key window. Return focus only while
            // the originating HUD still exists and is actually presented.
            defer { if self.visible, window?.isVisible == true { window?.makeKeyAndOrderFront(nil) } }
            switch result {
            case .success(let value): self.acceptLogin(cred: value.cred, region: value.region,
                signingToken: value.signingToken, deviceID: value.deviceID)
            case .failure(let error):
                if error != .cancelled { self.statusMessage = L10n.text("Sign-in could not finish. Please try again", "登录未完成，请重试") }
                self.changed()
            }
        }
        changed()
    }
    /// Internal seam for isolated tests; credentials come only from our explicit official-site login.
    func acceptLogin(cred: String, region: HypergryphAccountRegion, signingToken: String? = nil, deviceID: String? = nil) {
        cancelRequests(); cache.region = region
        let mutation = advanceAccountRevision(region)
        if pendingDisconnects.removeValue(forKey: region) != nil {
            // A new login supersedes the pending unlink, but must not revive
            // the old identity if that new login itself fails.
            credentials.removeValue(forKey: region); credentialDates.removeValue(forKey: region)
            cache.records.removeValue(forKey: region.rawValue)
        }
        lastAttempt = now(); busy = true; statusMessage = ""; changed()
        let token = generation
        let completion: (Result<HypergryphCredentials, HypergryphAPIError>) -> Void = { [weak self] result in
            guard let self, self.generation == token, self.accountRevisions[region] == mutation else { return }
            switch result {
            case .failure(let error): self.fail(error)
            case .success(let credentials):
                self.commitLoginCredentials(credentials, region: region, token: token, mutation: mutation)
            }
        }
        if let signingToken {
            // Mainland's page issues a device context with the pair; SKPORT's
            // never does. A session must match its region's shape exactly.
            let deviceValid = HypergryphAccountLoginPolicy.requiresDeviceID(region)
                ? deviceID.map(HypergryphAccountLoginPolicy.acceptsCredential) == true : deviceID == nil
            guard HypergryphAccountLoginPolicy.acceptsCredential(cred),
                  HypergryphAccountLoginPolicy.acceptsCredential(signingToken), deviceValid else { fail(.invalidCredentials); return }
            // Official login has already issued this complete signing pair.
            // Preserve it through the existing commit and first reads; rotating
            // it immediately adds a request before it has ever been used.
            commitLoginCredentials(HypergryphCredentials(cred: cred, signingToken: signingToken, deviceID: deviceID),
                                   region: region, token: token, mutation: mutation)
        } else if deviceID == nil {
            // Existing fixture callers and legacy integrations remain source
            // compatible. The official login bridge always sends a signing token.
            request = api.refreshCredentials(cred: cred, region: region, completion: completion)
        } else { fail(.invalidCredentials) }
    }
    private func advanceAccountRevision(_ region: HypergryphAccountRegion) -> Int {
        let value = (accountRevisions[region] ?? 0) &+ 1
        accountRevisions[region] = value; return value
    }
    private func commitLoginCredentials(_ value: HypergryphCredentials, region: HypergryphAccountRegion, token: Int, mutation: Int) {
        // An explicit sign-in may represent another person. Old community IDs
        // must never be retried with this new credential, even if saving or the
        // first binding read fails. The independently owned personal card stays.
        credentials.removeValue(forKey: region); credentialDates.removeValue(forKey: region)
        cache.records[region.rawValue] = RegionRecord()
        changed(save: true)
        let vault = vault
        pendingCredentialCommits += 1
        vaultQueue.async { [weak self] in
            let result = Result { try vault.save(value, region: region) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.pendingCredentialCommits = max(0, self.pendingCredentialCommits - 1)
                guard self.accountRevisions[region] == mutation else { return }
                switch result {
                case .success:
                    self.credentials[region] = value; self.credentialDates[region] = self.now()
                    self.cache.records[region.rawValue, default: RegionRecord()].linked = true
                    self.nextRefreshDates[region] = .distantPast
                    self.onEvent?("linked"); self.changed(save: true)
                    if self.generation == token, self.region == region, self.visible {
                        self.fetchBindings(value, token: token)
                    } else if self.region == region { self.busy = false }
                case .failure:
                    if self.region == region, self.generation == token {
                        self.busy = false
                        self.statusMessage = L10n.text("Keychain could not be updated. Try again", "无法更新钥匙串，请重试")
                        self.changed()
                    }
                }
            }
        }
    }
    private func cancelRequests() {
        manualRefreshPending = false; generation += 1; request?.cancel(); request = nil; avatar?.cancel(); avatar = nil; busy = false
        cancelPosition(resetFailures: true)
    }
    func disconnect() {
        let region = region
        guard pendingDisconnects[region] == nil else { return }
        cancelRequests(); login?.cancel(); login = nil
        let mutation = advanceAccountRevision(region), vault = vault
        pendingDisconnects[region] = mutation
        busy = true; changed()
        vaultQueue.async { [weak self] in
            let result = Result { try vault.remove(region: region) }
            DispatchQueue.main.async {
                guard let self, self.accountRevisions[region] == mutation else { return }
                self.pendingDisconnects.removeValue(forKey: region)
                if self.region == region { self.busy = false }
                switch result {
                case .success:
                    self.credentials.removeValue(forKey: region); self.credentialDates.removeValue(forKey: region)
                    self.cache.records.removeValue(forKey: region.rawValue)
                    self.nextRefreshDates.removeValue(forKey: region); self.lastAttemptDates.removeValue(forKey: region)
                    self.failureCounts.removeValue(forKey: region)
                    if self.region == region { self.avatarURL = nil; self.statusMessage = "" }
                    self.onEvent?("unlinked"); self.changed(save: true)
                case .failure:
                    if self.region == region {
                        self.statusMessage = L10n.text("Keychain could not be updated. Try again", "无法更新钥匙串，请重试")
                        self.changed()
                    }
                }
            }
        }
    }
    func refresh(manual: Bool = false) {
        guard visible, record.linked, !busy, !record.requiresReconnect, pendingDisconnects[region] == nil,
              now().timeIntervalSince(lastAttempt) >= 5 else { return }
        if !manual {
            let roles = rolesNeededForPresentation
            let dates = roles.compactMap { record.snapshots[$0.id]?.observedAt }
            if !dates.isEmpty, dates.count == roles.count,
               let oldest = dates.min(), now().timeIntervalSince(oldest) >= 0,
               now().timeIntervalSince(oldest) < Self.automaticRefreshInterval {
                nextRefresh = oldest.addingTimeInterval(Self.automaticRefreshInterval)
                return
            }
        }
        manualRefreshPending = manual
        lastAttempt = now(); busy = true; statusMessage = ""; let token = generation, region = region
        changed()
        loadCredentials(region, isCurrent: { [weak self] in self?.generation == token }) { [weak self] value in
            guard let self else { return }
            guard let value else { self.fail(.authenticationExpired); return }
            self.refreshSigningIfNeeded(value, token: token)
        }
    }
    /// The region's credentials: from memory, else read from the vault on its
    /// queue and kept only while `isCurrent` still holds back on the main
    /// queue. Nil means none could be read (sign in again). A stale read is
    /// dropped and reported to `stale`.
    private func loadCredentials(_ region: HypergryphAccountRegion, isCurrent: @escaping () -> Bool,
                                 stale: @escaping () -> Void = {}, completion: @escaping (HypergryphCredentials?) -> Void) {
        if let value = credentials[region] { completion(value); return }
        let vault = vault
        vaultQueue.async { [weak self] in
            let result = Result { try vault.load(region: region) }
            DispatchQueue.main.async {
                guard let self else { return }
                guard isCurrent() else { stale(); return }
                guard case .success(let value?) = result else { completion(nil); return }
                self.credentials[region] = value; completion(value)
            }
        }
    }
    private func refreshSigningIfNeeded(_ credentials: HypergryphCredentials, token: Int) {
        if let date = credentialDates[region], now().timeIntervalSince(date) < 1200 { fetchBindingsIfNeeded(credentials, token: token); return }
        request = api.refreshCredentials(credentials: credentials, region: region) { [weak self] result in
            guard let self, self.generation == token else { return }
            switch result {
            case .failure(let error): self.fail(error)
            case .success(let value): self.saveCredentials(value, region: self.region, token: token) { [weak self] in self?.fetchBindingsIfNeeded(value, token: token) }
            }
        }
    }
    private func saveCredentials(_ value: HypergryphCredentials, region: HypergryphAccountRegion, token: Int, completion: @escaping () -> Void) {
        let vault = vault
        pendingCredentialCommits += 1
        vaultQueue.async { [weak self] in
            let result = Result { try vault.save(value, region: region) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.pendingCredentialCommits = max(0, self.pendingCredentialCommits - 1)
                guard self.generation == token else { return }
                guard case .success = result else {
                    self.busy = false; self.statusMessage = L10n.text("Keychain could not be updated. Try again", "无法更新钥匙串，请重试"); self.changed(); return
                }
                self.credentials[region] = value; self.credentialDates[region] = self.now(); completion()
            }
        }
    }
    private func fetchBindingsIfNeeded(_ credentials: HypergryphCredentials, token: Int) {
        if let date = record.bindingsAt, now().timeIntervalSince(date) < 300, !record.roles.isEmpty { fetchProfiles(credentials, token: token); return }
        fetchBindings(credentials, token: token)
    }
    private func fetchBindings(_ credentials: HypergryphCredentials, token: Int) {
        request = api.bindings(credentials: credentials, region: region) { [weak self] result in
            guard let self, self.generation == token else { return }
            switch result {
            case .failure(let error): self.fail(error)
            case .success(let roles):
                var record = self.record
                record.roles = Array(roles.filter { $0.region == self.region && $0.isAvailable }.prefix(64)); record.bindingsAt = self.now()
                if !record.roles.contains(where: { $0.id == record.selectedRoleID }) {
                    record.selectedRoleID = record.roles.first { $0.game == .endfield && $0.isDefault }?.id
                        ?? record.roles.first { $0.game == .endfield }?.id ?? record.roles.first?.id
                }
                let valid = Set(record.roles.map(\.id)); record.snapshots = record.snapshots.filter { valid.contains($0.key) }
                self.cache.records[self.region.rawValue] = record; self.changed(save: true)
                self.fetchProfiles(credentials, token: token)
            }
        }
    }
    private var rolesNeededForPresentation: [HypergryphRole] {
        var roles = selectedRole.map { [$0] } ?? []
        if let game = headerGame, !roles.contains(where: { $0.game == game }), let role = record.roles.first(where: { $0.game == game }) { roles.append(role) }
        return roles
    }
    private func fetchProfiles(_ credentials: HypergryphCredentials, token: Int) {
        fetchNext(rolesNeededForPresentation, credentials: credentials, token: token)
    }
    private func fetchNext(_ roles: [HypergryphRole], credentials: HypergryphCredentials, token: Int) {
        guard let role = roles.first else {
            busy = false; request = nil; failures = 0; nextRefresh = now().addingTimeInterval(Self.automaticRefreshInterval)
            if record.roles.isEmpty { statusMessage = L10n.text("No linked game account found", "未找到已绑定的游戏账户") }
            applyProfile(); applyAvatar()
            if manualRefreshPending && selectedSnapshot != nil && statusMessage.isEmpty { onEvent?("synced") }
            manualRefreshPending = false
            changed(save: true); return
        }
        request = api.profile(role: role, credentials: credentials) { [weak self] result in
            guard let self, self.generation == token else { return }
            switch result {
            case .failure(let error): self.fail(error)
            case .success(let snapshot):
                guard snapshot.role.id == role.id else { self.fail(.invalidResponse); return }
                self.cache.records[self.region.rawValue, default: RegionRecord()].snapshots[role.id] = snapshot
                self.fetchNext(Array(roles.dropFirst()), credentials: credentials, token: token)
            }
        }
    }
    private func fail(_ error: HypergryphAPIError) {
        manualRefreshPending = false
        busy = false; request = nil; failures = min(5, failures + 1)
        nextRefresh = now().addingTimeInterval(min(900, 60 * pow(2, Double(failures - 1))))
        if Self.needsSignIn(error) { requireReconnect(); return }
        statusMessage = L10n.text("Sync unavailable. Saved data is preserved", "暂时无法同步，已保留上次数据")
        changed(save: true)
    }
    private static func needsSignIn(_ error: HypergryphAPIError) -> Bool {
        error == .authenticationExpired || error == .invalidCredentials
    }
    /// An expired or unusable community credential: the account asks to sign
    /// in again and stops automatic reads until then.
    private func requireReconnect() {
        cache.records[region.rawValue, default: RegionRecord()].requiresReconnect = true
        statusMessage = L10n.text("Sign in again to continue syncing", "请重新登录以继续同步")
        changed(save: true)
    }

    // MARK: OEM live location and map policy

    /// OEM shows in a shown HUD: the HUD's clock paces the reads.
    private var oemShowing: Bool { visible && oemVisible }
    /// The OEM role while its live location may be read at all: not
    /// recording, linked with no sign-in pending, and sharing.
    private var sharingRole: HypergryphRole? {
        guard !recording, record.linked, !record.requiresReconnect, pendingDisconnects[region] == nil,
              let role = oemRole, livePositionRoleIDs.contains(role.id) else { return nil }
        return role
    }
    /// The role whose live location is read now, or nil while reads must not
    /// run: while OEM shows, or during the Follow window for that role while
    /// Follow is on, before the window's end.
    private var livePositionRole: HypergryphRole? {
        guard let role = sharingRole else { return nil }
        if oemShowing { return role }
        guard let window = positionWindow, window.roleID == role.id, followsPosition, now() < window.end else { return nil }
        return role
    }
    /// OEM started or stopped showing. Showing, the HUD's clock takes the
    /// reads back (a Follow window ends, its reading kept). Stopping with
    /// Follow on while the role shares and the reads run opens the Follow
    /// window; otherwise the reads end and the reading goes.
    private func oemShowingChanged(from wasShowing: Bool) {
        guard wasShowing != oemShowing else { return }
        if oemShowing {
            positionTimer?.invalidate(); positionTimer = nil; positionWindow = nil
            return
        }
        guard followsPosition, !livePositionStopped, let role = sharingRole else { cancelPosition(resetFailures: true); return }
        positionWindow = (now().addingTimeInterval(Self.positionLinger), role.id)
        schedulePositionWindow()
    }
    /// The window's timer, due at the next read or the window's end (none while a read runs: its answer sets it).
    private func schedulePositionWindow() {
        positionTimer?.invalidate(); positionTimer = nil
        guard let window = positionWindow, !positionPending else { return }
        let due = min(nextPosition, window.end)
        positionTimer = schedule(max(0, due.timeIntervalSince(now())), false, 0) { [weak self] in
            guard let self else { return }
            self.positionTimer = nil
            self.endPositionWindowIfDone()
            guard self.positionWindow != nil else { return }
            self.tickPosition()
            self.schedulePositionWindow()
        }
    }
    /// A Follow window whose role may no longer be read (its end, Follow off,
    /// sharing off, Recording mode, a sign-out, another role or region) ends
    /// at once and drops the reading.
    private func endPositionWindowIfDone() {
        if positionWindow != nil, !oemShowing, livePositionRole == nil { cancelPosition(resetFailures: true) }
    }
    private func tickPosition() {
        dropPositionOfAnotherRole()
        guard let role = livePositionRole, !positionPending, !livePositionStopped,
              now().addingTimeInterval(Self.positionTickSlack) >= nextPosition else { return }
        let token = positionGeneration, region = region, started = now()
        positionRoleID = role.id; positionPending = true
        loadCredentials(region, isCurrent: { [weak self] in self?.positionGeneration == token }) { [weak self] value in
            guard let self else { return }
            guard let value else { self.cancelPosition(resetFailures: true); self.requireReconnect(); return }
            self.positionRequest = self.api.mapPosition(role: role, credentials: value) { [weak self] result in
                guard let self, self.positionGeneration == token else { return }
                self.positionRequest = nil; self.positionPending = false
                self.finishPosition(result, role: role, started: started)
            }
        }
    }
    private func finishPosition(_ result: Result<HypergryphMapPosition, HypergryphAPIError>, role: HypergryphRole, started: Date) {
        guard livePositionRole?.id == role.id else { cancelPosition(resetFailures: true); return }
        switch result {
        case .success(let position) where position.roleID == role.id:
            positionFailures = 0
            nextPosition = started.addingTimeInterval(position.isOnline ? Self.positionInterval : Self.offlinePositionInterval)
            mapPosition = position; positionChanged()
        case .failure(.cancelled): break
        case .failure(let error) where Self.needsSignIn(error):
            // Like a card read: an expired credential asks to sign in again.
            // Every other failure stays out of the Account page and its status.
            cancelPosition(resetFailures: true); requireReconnect()
        default:
            positionFailures = min(Self.positionFailureLimit, positionFailures + 1)
            nextPosition = started.addingTimeInterval(Self.offlinePositionInterval)
            // Stopped reads end a Follow window, the reading with it.
            if livePositionStopped, positionWindow != nil { cancelPosition(resetFailures: true); return }
            if livePositionStopped { positionChanged() }
        }
        schedulePositionWindow()
    }
    /// Ends the slot's read and drops its reading, and a Follow window with
    /// them. Hiding, OEM closing, a role, region or account change also
    /// clear the failure stop (D5).
    private func cancelPosition(resetFailures: Bool) {
        let hadReading = mapPosition != nil, wasStopped = livePositionStopped
        positionTimer?.invalidate(); positionTimer = nil; positionWindow = nil
        positionGeneration += 1; positionRequest?.cancel(); positionRequest = nil; positionPending = false
        positionRoleID = nil; nextPosition = .distantPast; mapPosition = nil
        if resetFailures { positionFailures = 0 }
        if hadReading || wasStopped != livePositionStopped { positionChanged() }
    }
    private func dropPositionOfAnotherRole() {
        if let id = positionRoleID, id != livePositionRole?.id { cancelPosition(resetFailures: true) }
    }
    private func positionChanged() { Array(positionObservers.values).forEach { $0() } }

    /// Accepts SKPORT's / Skland's map location policy for `role`, only from
    /// OEM's consent confirm. The POST is sent once and never retried. Like a
    /// Keychain write it outlives closing the HUD, and `completion` runs
    /// exactly once on the main queue. Only an expired credential changes the
    /// account (sign in again); OEM's progress file remembers the consent.
    func agreeMapPolicy(role: HypergryphRole, completion: @escaping (Result<Void, HypergryphAPIError>) -> Void) {
        let reply: (HypergryphAPIError) -> Void = { error in DispatchQueue.main.async { completion(.failure(error)) } }
        guard visible, record.linked, pendingDisconnects[region] == nil else { reply(.cancelled); return }
        guard !record.requiresReconnect else { reply(.authenticationExpired); return }
        guard role.game == .endfield, role.region == region, record.roles.contains(where: { $0.id == role.id }) else {
            reply(.invalidRole); return
        }
        let region = region, mutation = accountRevisions[region]
        let current: () -> Bool = { [weak self] in self?.region == region && self?.accountRevisions[region] == mutation }
        loadCredentials(region, isCurrent: current, stale: { reply(.cancelled) }) { [weak self] value in
            guard let self else { return }
            guard let value else { self.requireReconnect(); reply(.authenticationExpired); return }
            self.api.agreeMapPolicy(role: role, credentials: value) { [weak self] result in
                if case .failure(let error) = result, Self.needsSignIn(error), current() { self?.requireReconnect() }
                completion(result)
            }
        }
    }
    private func applyProfile() {
        guard cache.syncProfile, record.linked, let snapshot = selectedSnapshot, snapshot.role.game == .endfield, let profile else { return }
        let identity = snapshot.personalProfileIdentity, fields = syncFields
        do { try profile.update { value in
            if fields.contains(.uid) {
                value.gamePlayerID = snapshot.role.roleID
                value.playerIDOverride = nil
            }
            if fields.contains(.name), let name = identity.name { value.name = name; value.autoName = false }
            if fields.contains(.tag), let tag = identity.tag { value.tag = tag }
            if fields.contains(.awakening), let date = snapshot.createdAt {
                value.awakeningDate = date
                value.hasManualAwakeningDate = false
            }
            if fields.contains(.levels) {
                if let level = snapshot.level { value.permissionLevel = level }
                if let level = snapshot.worldLevel { value.explorationLevel = level }
            }
            if fields.contains(.counts) {
                if let count = snapshot.operatorCount { value.operatorsCount = count }
                if let count = snapshot.weaponCount { value.weaponsCount = count }
                if let count = snapshot.documentCount { value.archivesCount = count }
            }
        } } catch { statusMessage = L10n.text("The personal profile could not be saved", "无法保存个人名片") }
    }
    private func applyAvatar() {
        guard visible, cache.syncAvatar, record.linked, let snapshot = selectedSnapshot, snapshot.role.game == .endfield,
              let url = snapshot.avatarURL, url != avatarURL, let profile else { return }
        avatar?.cancel(); let loader = HypergryphAvatarLoader(); avatar = loader
        let token = generation
        loader.load(url: url) { [weak self, weak profile] result in
            guard let self, self.generation == token, self.cache.syncAvatar else { return }
            self.avatar = nil
            if case .success(let data) = result, let profile {
                let file = FileManager.default.temporaryDirectory.appendingPathComponent("EndfieldHUD-avatar-\(UUID().uuidString).png")
                defer { try? FileManager.default.removeItem(at: file) }
                self.applyingGameAvatar = true
                defer { self.applyingGameAvatar = false }
                do { try data.write(to: file); try profile.importImage(from: file, kind: .avatar); self.avatarURL = url }
                catch { self.statusMessage = L10n.text("Game avatar is unavailable", "游戏头像暂不可用"); self.changed() }
            }
        }
    }
}
