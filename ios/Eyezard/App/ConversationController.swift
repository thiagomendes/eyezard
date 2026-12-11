import Foundation
import UIKit

/// Runs one voice conversation: token → WebRTC → events, and reacts to the
/// glasses (tap pauses, folding ends) and to the "look" tool.
@MainActor
final class ConversationController: ObservableObject {
  enum Phase: Equatable {
    case idle
    case connecting
    case live
    case paused
    case failed(String)
  }

  struct Line: Identifiable, Equatable {
    enum Role { case user, assistant, system }
    let id = UUID()
    let role: Role
    var text: String
  }

  @Published private(set) var phase: Phase = .idle
  @Published private(set) var lines: [Line] = []
  @Published private(set) var isMuted = false
  @Published private(set) var isLooking = false
  @Published private(set) var route = ""
  @Published private(set) var activeModel = ""

  private let settings: AppSettings
  private let glasses: GlassesManager
  private let client = RealtimeClient()
  private var assistantDraft: [String: Int] = [:]  // response item id -> line index

  static let lookToolName = "look_through_glasses"

  init(settings: AppSettings, glasses: GlassesManager) {
    self.settings = settings
    self.glasses = glasses
    client.delegate = self
    glasses.onSessionEvent = { [weak self] event in
      self?.handleGlasses(event)
    }
    glasses.onSessionProblem = { [weak self] message in
      guard let self, self.isActive else { return }
      self.append(.system, "Óculos: \(message)")
    }
  }

  var isActive: Bool {
    switch phase {
    case .connecting, .live, .paused: return true
    default: return false
    }
  }

  // MARK: - Start / stop

  func start() async {
    guard !isActive else { return }
    guard let url = settings.tokenURL, !settings.appSecret.isEmpty else {
      phase = .failed(TokenError.notConfigured.localizedDescription)
      return
    }
    phase = .connecting
    lines.removeAll()
    assistantDraft.removeAll()
    isMuted = false

    do {
      let token = try await TokenService(url: url, appSecret: settings.appSecret)
        .fetchToken(model: settings.model, voice: settings.voice)
      activeModel = token.model
      try await client.connect(clientSecret: token.value, callsURL: token.callsURL)
      configureSession()
      glasses.startSession()
      route = RealtimeClient.currentRouteDescription
      if case .connecting = phase { phase = .live }
    } catch {
      client.close(keepState: true)
      phase = .failed(error.localizedDescription)
    }
  }

  func stop() {
    client.close()
    glasses.stopSession()
    phase = .idle
    isMuted = false
    isLooking = false
  }

  func toggleMute() {
    setMuted(!isMuted)
  }

  private func setMuted(_ muted: Bool) {
    isMuted = muted
    client.isMicEnabled = !muted
  }

  /// Interrupts whatever the assistant is saying.
  private func interrupt() {
    client.send(["type": "response.cancel"])
    client.send(["type": "output_audio_buffer.clear"])
  }

  // MARK: - Session setup

  private func configureSession() {
    let lookTool: [String: Any] = [
      "type": "function",
      "name": Self.lookToolName,
      "description": "Tira uma foto com a câmera dos óculos do usuário e a anexa à conversa. Use quando o usuário perguntar o que está vendo ou algo sobre o que está à frente dele.",
      "parameters": [
        "type": "object",
        "properties": [
          "reason": ["type": "string", "description": "O que o usuário quer saber sobre a cena."]
        ],
        "required": [String](),
      ] as [String: Any],
    ]
    client.send([
      "type": "session.update",
      "session": [
        "type": "realtime",
        "tools": [lookTool],
        "tool_choice": "auto",
      ] as [String: Any],
    ])
  }

  // MARK: - Glasses events

  private func handleGlasses(_ event: GlassesManager.SessionEvent) {
    guard isActive else { return }
    switch event {
    case .paused:
      // A tap on the glasses pauses the session: stop listening and talking.
      interrupt()
      setMuted(true)
      phase = .paused
      append(.system, "Pausado pelos óculos")
    case .resumed:
      setMuted(false)
      phase = .live
      append(.system, "Retomado")
    case .stopped:
      // Folding the hinges ends the device session; end the conversation too.
      append(.system, "Óculos fechados, conversa encerrada")
      stop()
    }
  }

  // MARK: - Look

  /// Manual "look" from the button: photo + a request to describe it.
  func lookNow() async {
    guard phase == .live || phase == .paused else { return }
    do {
      let image = try await captureForModel()
      sendImage(image, prompt: "Descreva rapidamente o que estou vendo.")
      client.send(["type": "response.create"])
    } catch {
      append(.system, error.localizedDescription)
    }
  }

  private func handleLookTool(callId: String) async {
    var output: String
    var image: String?
    do {
      image = try await captureForModel()
      output = "{\"status\":\"ok\",\"note\":\"A foto foi anexada na mensagem seguinte.\"}"
    } catch {
      output = "{\"status\":\"unavailable\",\"reason\":\(jsonString(error.localizedDescription))}"
    }
    client.send([
      "type": "conversation.item.create",
      "item": ["type": "function_call_output", "call_id": callId, "output": output] as [String: Any],
    ])
    if let image {
      sendImage(image, prompt: nil)
    }
    client.send(["type": "response.create"])
  }

  /// Captures a photo and returns it as a small JPEG data URL.
  private func captureForModel() async throws -> String {
    isLooking = true
    defer { isLooking = false }
    append(.system, "Olhando pelos óculos…")
    let data = try await glasses.capturePhoto()
    guard let image = UIImage(data: data) else { throw GlassesError.cameraUnavailable }
    let small = image.scaledToFit(maxSide: 768)
    guard let jpeg = small.jpegData(compressionQuality: 0.55) else { throw GlassesError.cameraUnavailable }
    return "data:image/jpeg;base64," + jpeg.base64EncodedString()
  }

  private func sendImage(_ dataURL: String, prompt: String?) {
    var content: [[String: Any]] = [["type": "input_image", "image_url": dataURL]]
    if let prompt {
      content.append(["type": "input_text", "text": prompt])
    }
    client.send([
      "type": "conversation.item.create",
      "item": ["type": "message", "role": "user", "content": content] as [String: Any],
    ])
  }

  // MARK: - Transcript

  private func append(_ role: Line.Role, _ text: String) {
    lines.append(Line(role: role, text: text))
    if lines.count > 200 { lines.removeFirst(lines.count - 200) }
  }

  private func jsonString(_ s: String) -> String {
    let data = (try? JSONSerialization.data(withJSONObject: [s])) ?? Data("[\"\"]".utf8)
    let array = String(data: data, encoding: .utf8) ?? "[\"\"]"
    return String(array.dropFirst().dropLast())
  }

  private func handle(_ event: [String: Any]) {
    guard let type = event["type"] as? String else { return }
    switch type {
    case "conversation.item.input_audio_transcription.completed":
      if let text = (event["transcript"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
        append(.user, text)
      }

    case "response.output_audio_transcript.delta":
      guard let itemId = event["item_id"] as? String, let delta = event["delta"] as? String else { return }
      if let index = assistantDraft[itemId], lines.indices.contains(index) {
        lines[index].text += delta
      } else {
        append(.assistant, delta)
        assistantDraft[itemId] = lines.count - 1
      }

    case "response.output_audio_transcript.done":
      guard let itemId = event["item_id"] as? String else { return }
      if let index = assistantDraft[itemId], lines.indices.contains(index),
        let transcript = event["transcript"] as? String
      {
        lines[index].text = transcript
      }
      assistantDraft[itemId] = nil

    case "response.output_item.done":
      guard let item = event["item"] as? [String: Any],
        item["type"] as? String == "function_call",
        item["name"] as? String == Self.lookToolName,
        let callId = item["call_id"] as? String
      else { return }
      Task { await handleLookTool(callId: callId) }

    case "error":
      let error = event["error"] as? [String: Any]
      let message = (error?["message"] as? String) ?? "erro desconhecido"
      append(.system, "Erro: \(message)")

    default:
      break
    }
  }
}

extension ConversationController: RealtimeClientDelegate {
  nonisolated func realtimeClient(_ client: RealtimeClient, didChange state: RealtimeClient.State) {
    Task { @MainActor in
      switch state {
      case .failed(let reason):
        if self.isActive {
          self.glasses.stopSession()
          self.phase = .failed("Conexão caiu: \(reason)")
        }
      case .closed:
        if self.isActive, self.phase != .connecting {
          self.glasses.stopSession()
          self.phase = .idle
        }
      case .connected:
        self.route = RealtimeClient.currentRouteDescription
      default:
        break
      }
    }
  }

  nonisolated func realtimeClient(_ client: RealtimeClient, didReceive event: [String: Any]) {
    // Called on the main queue by RealtimeClient.
    MainActor.assumeIsolated { self.handle(event) }
  }
}

private extension UIImage {
  func scaledToFit(maxSide: CGFloat) -> UIImage {
    let longest = max(size.width, size.height)
    guard longest > maxSide else { return self }
    let scale = maxSide / longest
    let target = CGSize(width: size.width * scale, height: size.height * scale)
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    return UIGraphicsImageRenderer(size: target, format: format).image { _ in
      draw(in: CGRect(origin: .zero, size: target))
    }
  }
}
