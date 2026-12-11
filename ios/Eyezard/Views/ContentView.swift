import MWDATCore
import SwiftUI

struct ContentView: View {
  @EnvironmentObject private var settings: AppSettings
  @EnvironmentObject private var glasses: GlassesManager
  @EnvironmentObject private var conversation: ConversationController
  @State private var showSettings = false

  var body: some View {
    NavigationStack {
      VStack(spacing: 16) {
        GlassesCard()
        TalkButton()
        if conversation.isActive {
          controls
        }
        statusText
        TranscriptView(lines: conversation.lines)
      }
      .padding()
      .navigationTitle("Eyezard")
      .toolbar {
        ToolbarItem(placement: .topBarTrailing) {
          Button {
            showSettings = true
          } label: {
            Image(systemName: "gearshape")
          }
          .accessibilityLabel("Ajustes")
        }
      }
      .sheet(isPresented: $showSettings) {
        SettingsView()
      }
      .alert(
        "Óculos",
        isPresented: Binding(get: { glasses.lastError != nil }, set: { if !$0 { glasses.lastError = nil } })
      ) {
        Button("OK", role: .cancel) {}
      } message: {
        Text(glasses.lastError ?? "")
      }
    }
  }

  private var controls: some View {
    HStack(spacing: 12) {
      Button {
        conversation.toggleMute()
      } label: {
        Label(conversation.isMuted ? "Ativar mic" : "Silenciar", systemImage: conversation.isMuted ? "mic.slash.fill" : "mic.fill")
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.bordered)

      Button {
        Task { await conversation.lookNow() }
      } label: {
        Label("Olhar", systemImage: "eye")
          .frame(maxWidth: .infinity)
      }
      .buttonStyle(.bordered)
      .disabled(!glasses.isRegistered || conversation.isLooking)
    }
  }

  @ViewBuilder private var statusText: some View {
    switch conversation.phase {
    case .failed(let message):
      Text(message)
        .font(.footnote)
        .foregroundStyle(.red)
        .multilineTextAlignment(.center)
    case .live, .paused:
      VStack(spacing: 2) {
        Text(conversation.activeModel).font(.caption.monospaced())
        Text(conversation.route).font(.caption2)
      }
      .foregroundStyle(.secondary)
    default:
      if !settings.isConfigured {
        Text("Configure o backend nos ajustes para começar.")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
    }
  }
}

private struct TalkButton: View {
  @EnvironmentObject private var conversation: ConversationController

  var body: some View {
    Button {
      if conversation.isActive {
        conversation.stop()
      } else {
        Task { await conversation.start() }
      }
    } label: {
      VStack(spacing: 8) {
        Image(systemName: icon)
          .font(.system(size: 44, weight: .semibold))
        Text(title)
          .font(.headline)
      }
      .frame(width: 180, height: 180)
      .background(Circle().fill(color.gradient))
      .foregroundStyle(.white)
    }
    .buttonStyle(.plain)
    .disabled(conversation.phase == .connecting)
    .accessibilityLabel(title)
  }

  private var title: String {
    switch conversation.phase {
    case .connecting: return "Conectando…"
    case .live: return "Encerrar"
    case .paused: return "Pausado"
    default: return "Conversar"
    }
  }

  private var icon: String {
    switch conversation.phase {
    case .connecting: return "ellipsis"
    case .live: return "waveform"
    case .paused: return "pause.fill"
    default: return "mic.fill"
    }
  }

  private var color: Color {
    switch conversation.phase {
    case .live: return .indigo
    case .paused: return .orange
    case .connecting: return .gray
    default: return .accentColor
    }
  }
}

private struct GlassesCard: View {
  @EnvironmentObject private var glasses: GlassesManager

  var body: some View {
    HStack(alignment: .center, spacing: 12) {
      Image(systemName: "eyeglasses")
        .font(.title2)
        .foregroundStyle(glasses.isRegistered ? Color.accentColor : .secondary)
      VStack(alignment: .leading, spacing: 2) {
        Text(title).font(.subheadline.weight(.semibold))
        Text(detail).font(.caption).foregroundStyle(.secondary)
        if glasses.isRegistered, let problem = glasses.sessionProblem {
          Text(problem).font(.caption).foregroundStyle(.orange)
        }
      }
      Spacer()
      action
    }
    .padding(12)
    .background(RoundedRectangle(cornerRadius: 14).fill(Color(.secondarySystemBackground)))
  }

  private var title: String {
    switch glasses.registrationState {
    case .registered: return "Óculos conectados ao Eyezard"
    case .registering: return "Conectando pelo Meta AI…"
    case .available: return "Óculos não conectados"
    case .unavailable: return "Meta AI indisponível"
    @unknown default: return "Óculos"
    }
  }

  private var detail: String {
    if glasses.isRegistered {
      let session = glasses.sessionState.map { "sessão: \($0.description)" } ?? "sem sessão ativa"
      let camera = glasses.cameraGranted ? "câmera liberada" : "câmera não liberada"
      return "\(glasses.deviceCount) dispositivo(s) · \(session) · \(camera)"
    }
    return "Sem conexão, o áudio usa a rota Bluetooth atual."
  }

  @ViewBuilder private var action: some View {
    if glasses.isRegistered, glasses.pendingUpdate != nil {
      Button("Atualizar") { Task { await glasses.openPendingUpdate() } }
        .buttonStyle(.borderedProminent)
    } else {
      registrationAction
    }
  }

  @ViewBuilder private var registrationAction: some View {
    switch glasses.registrationState {
    case .available:
      Button("Conectar") { Task { await glasses.connect() } }
        .buttonStyle(.borderedProminent)
    case .registered where !glasses.cameraGranted:
      Button("Câmera") { Task { await glasses.requestCameraPermission() } }
        .buttonStyle(.bordered)
    default:
      EmptyView()
    }
  }
}

private struct TranscriptView: View {
  let lines: [ConversationController.Line]

  var body: some View {
    ScrollViewReader { proxy in
      ScrollView {
        LazyVStack(alignment: .leading, spacing: 8) {
          ForEach(lines) { line in
            row(line).id(line.id)
          }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
      .onChange(of: lines.count) { _, _ in
        if let last = lines.last {
          withAnimation { proxy.scrollTo(last.id, anchor: .bottom) }
        }
      }
    }
  }

  @ViewBuilder private func row(_ line: ConversationController.Line) -> some View {
    switch line.role {
    case .user:
      Text(line.text)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color.accentColor.opacity(0.15)))
        .frame(maxWidth: .infinity, alignment: .trailing)
    case .assistant:
      Text(line.text)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.secondarySystemBackground)))
        .frame(maxWidth: .infinity, alignment: .leading)
    case .system:
      Text(line.text)
        .font(.caption)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, alignment: .center)
    }
  }
}
