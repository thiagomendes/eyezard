import SwiftUI

struct SettingsView: View {
  @EnvironmentObject private var settings: AppSettings
  @EnvironmentObject private var glasses: GlassesManager
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      Form {
        Section {
          TextField("eyezard-api.azurewebsites.net", text: $settings.backendHost)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
          SecureField("Segredo do app", text: $settings.appSecret)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        } header: {
          Text("Backend")
        } footer: {
          Text("O mesmo valor de EYEZARD_APP_SECRET configurado na Azure. Fica guardado no Keychain.")
        }

        Section("Modelo") {
          Picker("Modelo", selection: $settings.model) {
            ForEach(AppSettings.models, id: \.self) { Text($0).tag($0) }
          }
          Picker("Voz", selection: $settings.voice) {
            ForEach(AppSettings.voices, id: \.self) { Text($0).tag($0) }
          }
        }

        Section("Óculos") {
          if glasses.isRegistered {
            Button("Desconectar do Meta AI", role: .destructive) {
              Task { await glasses.disconnect() }
            }
          } else {
            Button("Conectar pelo Meta AI") {
              Task { await glasses.connect() }
            }
          }
        }

        Section {
          LabeledContent("Versão", value: version)
        }
      }
      .navigationTitle("Ajustes")
      .toolbar {
        ToolbarItem(placement: .confirmationAction) {
          Button("OK") { dismiss() }
        }
      }
    }
  }

  private var version: String {
    let info = Bundle.main.infoDictionary
    let short = info?["CFBundleShortVersionString"] as? String ?? "?"
    let build = info?["CFBundleVersion"] as? String ?? "?"
    return "\(short) (\(build))"
  }
}
