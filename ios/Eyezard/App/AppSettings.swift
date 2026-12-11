import Foundation
import Security

/// User-editable settings. Defaults come from Info.plist (filled at build time
/// from Secrets.xcconfig); anything typed in the settings screen wins.
@MainActor
final class AppSettings: ObservableObject {
  static let models = ["gpt-realtime-2.1-mini", "gpt-realtime-2.1"]
  static let voices = ["marin", "cedar", "alloy", "ash", "ballad", "coral", "echo", "sage", "shimmer", "verse"]

  @Published var backendHost: String {
    didSet { UserDefaults.standard.set(backendHost, forKey: Keys.backendHost) }
  }
  @Published var appSecret: String {
    didSet { Keychain.set(appSecret, for: Keys.appSecret) }
  }
  @Published var model: String {
    didSet { UserDefaults.standard.set(model, forKey: Keys.model) }
  }
  @Published var voice: String {
    didSet { UserDefaults.standard.set(voice, forKey: Keys.voice) }
  }

  private enum Keys {
    static let backendHost = "backendHost"
    static let appSecret = "appSecret"
    static let model = "model"
    static let voice = "voice"
  }

  init() {
    let info = Bundle.main.infoDictionary ?? [:]
    let plistHost = (info["EyezardBackendHost"] as? String) ?? ""
    let plistSecret = (info["EyezardAppSecret"] as? String) ?? ""

    backendHost = UserDefaults.standard.string(forKey: Keys.backendHost).nonEmpty ?? plistHost
    appSecret = Keychain.get(Keys.appSecret).nonEmpty ?? plistSecret
    let savedModel = UserDefaults.standard.string(forKey: Keys.model) ?? ""
    model = Self.models.contains(savedModel) ? savedModel : Self.models[0]
    let savedVoice = UserDefaults.standard.string(forKey: Keys.voice) ?? ""
    voice = Self.voices.contains(savedVoice) ? savedVoice : "marin"
  }

  /// https URL of the token endpoint, or nil when the host isn't set.
  var tokenURL: URL? {
    var host = backendHost.trimmingCharacters(in: .whitespacesAndNewlines)
    if host.isEmpty { return nil }
    if !host.hasPrefix("http://") && !host.hasPrefix("https://") {
      host = "https://" + host
    }
    while host.hasSuffix("/") { host.removeLast() }
    return URL(string: host + "/api/token")
  }

  var isConfigured: Bool { tokenURL != nil && !appSecret.isEmpty }
}

private extension Optional where Wrapped == String {
  var nonEmpty: String? {
    guard let value = self, !value.isEmpty else { return nil }
    return value
  }
}

/// Minimal Keychain wrapper for the app secret.
enum Keychain {
  private static let service = "dev.tmdevlab.eyezard"

  static func get(_ key: String) -> String? {
    let query: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: key,
      kSecReturnData as String: true,
      kSecMatchLimit as String: kSecMatchLimitOne,
    ]
    var item: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
      let data = item as? Data
    else { return nil }
    return String(data: data, encoding: .utf8)
  }

  static func set(_ value: String, for key: String) {
    let base: [String: Any] = [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: key,
    ]
    SecItemDelete(base as CFDictionary)
    guard !value.isEmpty else { return }
    var add = base
    add[kSecValueData as String] = Data(value.utf8)
    add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
    SecItemAdd(add as CFDictionary, nil)
  }
}
