import MWDATCore
import SwiftUI
import os

let log = Logger(subsystem: "dev.tmdevlab.eyezard", category: "app")

@main
struct EyezardApp: App {
  @StateObject private var settings: AppSettings
  @StateObject private var glasses: GlassesManager
  @StateObject private var conversation: ConversationController

  init() {
    // The Wearables SDK must be configured once, before Wearables.shared is used.
    do {
      try Wearables.configure()
    } catch {
      log.error("Wearables.configure failed: \(String(describing: error), privacy: .public)")
    }
    let settings = AppSettings()
    let glasses = GlassesManager()
    _settings = StateObject(wrappedValue: settings)
    _glasses = StateObject(wrappedValue: glasses)
    _conversation = StateObject(wrappedValue: ConversationController(settings: settings, glasses: glasses))
  }

  var body: some Scene {
    WindowGroup {
      ContentView()
        .environmentObject(settings)
        .environmentObject(glasses)
        .environmentObject(conversation)
        .onOpenURL { url in
          Task { await glasses.handleCallback(url) }
        }
    }
  }
}
