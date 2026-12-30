import FamilyControls
import Foundation
import ManagedSettings

/// The bridge between the app and its three Screen Time extensions. The app
/// group is the only shared storage: app tokens are opaque, so the extension
/// cannot re-derive the selection by itself.
enum FocusShared {
    static let appGroup = "group.com.baike.bnotemobile"

    enum Key {
        static let mode = "focus.shield.mode"
        static let selection = "focus.shield.selection"
        static let planEnabled = "focus.plan.enabled"
        static let focusHours = "focus.plan.hours"
        static let sessionEnd = "focus.session.end"
        static let sessionID = "focus.session.id"
    }

    static var defaults: UserDefaults {
        UserDefaults(suiteName: appGroup) ?? .standard
    }

    static var mode: FocusShieldMode {
        get { FocusShieldMode(rawValue: defaults.string(forKey: Key.mode) ?? "") ?? .off }
        set { defaults.set(newValue.rawValue, forKey: Key.mode) }
    }

    static var selection: FamilyActivitySelection {
        get {
            guard let data = defaults.data(forKey: Key.selection),
                  let decoded = try? JSONDecoder().decode(FamilyActivitySelection.self, from: data)
            else { return FamilyActivitySelection() }
            return decoded
        }
        set {
            guard let data = try? JSONEncoder().encode(newValue) else { return }
            defaults.set(data, forKey: Key.selection)
        }
    }

    static var planEnabled: Bool {
        get { defaults.bool(forKey: Key.planEnabled) }
        set { defaults.set(newValue, forKey: Key.planEnabled) }
    }

    static var focusHours: [Int] {
        get { (defaults.array(forKey: Key.focusHours) as? [Int]) ?? [] }
        set { defaults.set(newValue, forKey: Key.focusHours) }
    }

    static var sessionEnd: Date? {
        get {
            let value = defaults.double(forKey: Key.sessionEnd)
            return value > 0 ? Date(timeIntervalSince1970: value) : nil
        }
        set {
            if let newValue {
                defaults.set(newValue.timeIntervalSince1970, forKey: Key.sessionEnd)
            } else {
                defaults.removeObject(forKey: Key.sessionEnd)
            }
        }
    }

    static var sessionID: String? {
        get { defaults.string(forKey: Key.sessionID) }
        set { defaults.set(newValue, forKey: Key.sessionID) }
    }

    /// Whole minutes left in the running stretch, for the shield copy. Nil
    /// when the shield was applied by the plan rather than by a session.
    static func remainingMinutes(now: Date = Date()) -> Int? {
        guard let end = sessionEnd, end > now else { return nil }
        return max(1, Int(end.timeIntervalSince(now) / 60))
    }

    static func clearSession() {
        sessionEnd = nil
        sessionID = nil
    }
}

/// Where the shields live. Session shields and plan shields use separate
/// stores so ending a manual stretch cannot clear an hour the plan is still
/// holding, and vice versa.
enum FocusShield {
    static var sessionStore: ManagedSettingsStore.Name {
        ManagedSettingsStore.Name("bnote.focus.session")
    }

    static var scheduleStore: ManagedSettingsStore.Name {
        ManagedSettingsStore.Name("bnote.focus.schedule")
    }

    static func applySession() {
        let mode = FocusShared.mode
        guard mode != .off else { return }
        apply(mode: mode, selection: FocusShared.selection, to: sessionStore)
    }

    static func applySchedule() {
        guard FocusShared.planEnabled else { return }
        let mode = FocusShared.mode
        guard mode != .off else { return }
        apply(mode: mode, selection: FocusShared.selection, to: scheduleStore)
    }

    static func clearSession() {
        ManagedSettingsStore(named: sessionStore).clearAllSettings()
    }

    static func clearSchedule() {
        ManagedSettingsStore(named: scheduleStore).clearAllSettings()
    }

    /// `.selected` shields exactly what the picker returned. The "everything
    /// except" mode uses the category policy's all-except form, so the whole
    /// device is shielded except the allowed apps and domains. Categories
    /// cannot be excepted by that API; the settings page says so.
    static func apply(
        mode: FocusShieldMode,
        selection: FamilyActivitySelection,
        to name: ManagedSettingsStore.Name
    ) {
        let store = ManagedSettingsStore(named: name)
        store.clearAllSettings()
        switch mode {
        case .off:
            return
        case .selected:
            store.shield.applications = selection.applicationTokens.isEmpty ? nil : selection.applicationTokens
            store.shield.applicationCategories = selection.categoryTokens.isEmpty
                ? nil
                : .specific(selection.categoryTokens)
            store.shield.webDomains = selection.webDomainTokens.isEmpty ? nil : selection.webDomainTokens
            store.shield.webDomainCategories = nil
        case .everythingExceptAllowed:
            store.shield.applications = nil
            store.shield.applicationCategories = .all(except: selection.applicationTokens)
            store.shield.webDomains = nil
            store.shield.webDomainCategories = .all(except: selection.webDomainTokens)
        }
    }
}
