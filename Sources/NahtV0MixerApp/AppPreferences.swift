import AppKit
import Combine
import MixerCore

enum MixerPreferenceMigration {
    // Build 7 already used this marker. Keep it to avoid resurrecting settings
    // a user has since removed from the MeLab domain.
    private static let marker = "migratedMixerPreferences024"

    static func migrateIfNeeded() {
        guard !completed(.standard, marker) else { return }
        migrateIfNeeded(destination: .standard,
                        legacy: UserDefaults(suiteName: "vn.levie.NahtV0Mixer"),
                        fallback: UserDefaults(suiteName: "com.levie.NahtV0Mixer"))
    }

    static func migrateIfNeeded(destination: UserDefaults, legacy: UserDefaults?, fallback: UserDefaults? = nil) {
        guard !completed(destination, marker), !completed(destination, "MeLabImportedV1") else { return }
        // Avoid restoring items cleared after the prior com.levie → vn.levie migration.
        let original = completed(legacy, "migratedLegacyBundlePreferences") ? nil : fallback
        for key in ["interfaceLanguage", "interfaceTheme", "applicationLevels.v1", "perAppMixerEnabled", "SUEnableAutomaticChecks"] {
            guard destination.object(forKey: key) == nil,
                  let value = legacy?.object(forKey: key) ?? original?.object(forKey: key),
                  valid(value, for: key) else { continue }
            destination.set(value, forKey: key)
        }
        destination.set(true, forKey: marker)
    }

    private static func completed(_ defaults: UserDefaults?, _ key: String) -> Bool {
        guard let value = defaults?.object(forKey: key) as? NSNumber,
              CFGetTypeID(value) == CFBooleanGetTypeID() else { return false }
        return value.boolValue
    }

    private static func valid(_ value: Any, for key: String) -> Bool {
        switch key {
        case "interfaceLanguage":
            return (value as? String).flatMap(MixerLanguage.init(rawValue:)) != nil
        case "interfaceTheme":
            return (value as? String).flatMap(MixerTheme.init(rawValue:)) != nil
        case "perAppMixerEnabled", "SUEnableAutomaticChecks":
            // UserDefaults.bool(forKey:) also accepts strings and numbers.
            // Never activate capture from a malformed legacy value.
            guard let number = value as? NSNumber else { return false }
            return CFGetTypeID(number) == CFBooleanGetTypeID()
        case "applicationLevels.v1":
            guard let data = value as? Data, data.count <= 1_048_576,
                  let levels = try? JSONDecoder().decode([String: ApplicationLevel].self, from: data) else { return false }
            return levels.allSatisfy { id, level in
                !id.isEmpty && id.count <= 512 && !id.hasPrefix("process:") && (0...1).contains(level.volume)
            }
        default:
            return false
        }
    }
}

enum MixerLanguage: String, CaseIterable, Identifiable {
    case system, english, vietnamese
    var id: String { rawValue }

    func languageCode(preferredLanguages: [String] = Locale.preferredLanguages) -> String {
        switch self {
        case .english: return "en"
        case .vietnamese: return "vi"
        case .system: return preferredLanguages.first?.lowercased().hasPrefix("vi") == true ? "vi" : "en"
        }
    }
}

enum MixerTheme: String, CaseIterable, Identifiable {
    case system, light, dark
    var id: String { rawValue }
    var appearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light: return NSAppearance(named: .aqua)
        case .dark: return NSAppearance(named: .darkAqua)
        }
    }
}

@MainActor
final class AppPreferences: ObservableObject {
    static let shared = AppPreferences()
    private let defaults: UserDefaults
    @Published var language: MixerLanguage {
        didSet { defaults.set(language.rawValue, forKey: "interfaceLanguage") }
    }
    @Published var theme: MixerTheme {
        didSet { defaults.set(theme.rawValue, forKey: "interfaceTheme") }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        language = defaults.string(forKey: "interfaceLanguage").flatMap(MixerLanguage.init(rawValue:)) ?? .system
        theme = defaults.string(forKey: "interfaceTheme").flatMap(MixerTheme.init(rawValue:)) ?? .system
    }

    func text(_ english: String) -> String {
        LocalText.text(english, languageCode: language.languageCode())
    }
}
