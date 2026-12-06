import Foundation

/// Availability for server-backed reads and controls. HTTP errors say nothing about
/// the network path; Work Offline deliberately withholds reads even on a live path.
@MainActor
@Observable
public final class OnlineAvailability {
    /// The Work Offline preference.
    static let workOfflineKey = "schrift.workOffline"

    private let connectivity: ConnectivityMonitor?
    private let userDefaults: UserDefaults
    private var preferenceRevision = 0
    private var lastWorkOffline: Bool

    public struct Token: Hashable {
        let pathRevision: Int
        let preferenceRevision: Int
        let workOffline: Bool
    }

    public init(connectivity: ConnectivityMonitor? = nil, userDefaults: UserDefaults = .standard) {
        self.connectivity = connectivity
        self.userDefaults = userDefaults
        lastWorkOffline = userDefaults.bool(forKey: Self.workOfflineKey)
    }

    public var isOffline: Bool {
        // Register the preference dependency, but read the actual value at the request
        // boundary too: an AppStorage onChange may not have run yet.
        _ = preferenceRevision
        return userDefaults.bool(forKey: Self.workOfflineKey) || connectivity?.isReachable == false
    }

    /// Whether the Work Offline preference is on — a deliberate user choice, so status chrome
    /// may show it immediately where it debounces the path/transport evidence
    /// (`DebouncedStatus`). Status display only.
    public var isWorkOffline: Bool {
        _ = preferenceRevision
        return userDefaults.bool(forKey: Self.workOfflineKey)
    }

    /// Whether status chrome should read as offline: `isOffline` plus transport evidence
    /// that the server cannot be reached despite a satisfied path (Wi-Fi without
    /// internet). For status display only (banner, save status, sync caption) — never
    /// for gating controls or `permitsResponse`, since a control disabled on failure
    /// evidence would make no request and could never recover.
    public var showsOfflineStatus: Bool { isOffline || connectivity?.serverUnreachable == true }

    /// The path/transport half of `showsOfflineStatus` — everything except the Work Offline
    /// preference. This is what status chrome debounces (`DebouncedStatus`); the preference is
    /// OR-ed in outside the debounce so turning it off hides the banner at once. Status only.
    public var transportOfflineEvidence: Bool {
        connectivity?.isReachable == false || connectivity?.serverUnreachable == true
    }

    /// Whether the connection itself looks down — path down or transport evidence — and
    /// **not** the Work Offline preference. Work Offline withholds reads but still sends
    /// saves, so a save in flight under it is genuinely saving; the editor's save status
    /// reads this rather than `showsOfflineStatus`. Status display only.
    public var connectionAppearsDown: Bool { connectivity?.appearsOffline == true }

    public var token: Token {
        Token(
            pathRevision: connectivity?.revision ?? 0, preferenceRevision: preferenceRevision,
            workOffline: userDefaults.bool(forKey: Self.workOfflineKey))
    }

    public func preferencesChanged() {
        let workOffline = userDefaults.bool(forKey: Self.workOfflineKey)
        guard workOffline != lastWorkOffline else { return }
        lastWorkOffline = workOffline
        preferenceRevision += 1
    }

    public func permitsResponse(for token: Token) -> Bool {
        !isOffline && self.token == token
    }
}
