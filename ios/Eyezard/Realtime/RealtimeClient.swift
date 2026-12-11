import AVFoundation
import Foundation
import WebRTC

protocol RealtimeClientDelegate: AnyObject {
  func realtimeClient(_ client: RealtimeClient, didChange state: RealtimeClient.State)
  func realtimeClient(_ client: RealtimeClient, didReceive event: [String: Any])
}

enum RealtimeError: LocalizedError {
  case peerConnection
  case dataChannel
  case sdp(String)
  case http(Int, String)
  case untrustedEndpoint

  var errorDescription: String? {
    switch self {
    case .peerConnection: return "Não consegui criar a conexão WebRTC."
    case .dataChannel: return "Não consegui abrir o canal de eventos."
    case .sdp(let detail): return "Falha na negociação WebRTC: \(detail)"
    case .http(let code, let body): return "O serviço de voz recusou a conexão (\(code)): \(body)"
    case .untrustedEndpoint: return "O backend indicou um endereço de voz desconhecido."
    }
  }
}

/// WebRTC connection to the OpenAI Realtime API.
///
/// Audio goes both ways as an Opus media track; JSON events travel on the
/// `oai-events` data channel. The audio session prefers the Bluetooth HFP
/// route, which is how the Ray-Ban Meta glasses expose their mic and speakers.
final class RealtimeClient: NSObject {
  enum State: Equatable {
    case idle
    case connecting
    case connected
    case closed
    case failed(String)
  }

  static let defaultCallsURL = URL(string: "https://api.openai.com/v1/realtime/calls")!

  /// The ephemeral key goes only to OpenAI or to an Azure OpenAI / Foundry
  /// resource, whatever the backend says.
  static func isTrustedCallsURL(_ url: URL) -> Bool {
    guard url.scheme == "https", let host = url.host?.lowercased() else { return false }
    if host == "api.openai.com" { return true }
    let azureSuffixes = [".openai.azure.com", ".services.ai.azure.com", ".cognitiveservices.azure.com"]
    return azureSuffixes.contains { host.hasSuffix($0) }
  }

  private var callsURL = RealtimeClient.defaultCallsURL

  private static let factory: RTCPeerConnectionFactory = {
    RTCInitializeSSL()
    return RTCPeerConnectionFactory()
  }()

  weak var delegate: RealtimeClientDelegate?

  private(set) var state: State = .idle {
    didSet {
      guard state != oldValue else { return }
      let newState = state
      DispatchQueue.main.async { self.delegate?.realtimeClient(self, didChange: newState) }
    }
  }

  private var peerConnection: RTCPeerConnection?
  private var dataChannel: RTCDataChannel?
  private var localAudioTrack: RTCAudioTrack?
  private var pendingEvents: [Data] = []
  private var gatheringWaiters: [CheckedContinuation<Void, Never>] = []
  private let lock = NSLock()

  var isMicEnabled: Bool {
    get { localAudioTrack?.isEnabled ?? false }
    set { localAudioTrack?.isEnabled = newValue }
  }

  // MARK: - Connect / close

  func connect(clientSecret: String, callsURL: URL? = nil) async throws {
    close()
    if let callsURL {
      guard Self.isTrustedCallsURL(callsURL) else { throw RealtimeError.untrustedEndpoint }
      self.callsURL = callsURL
    } else {
      self.callsURL = Self.defaultCallsURL
    }
    state = .connecting
    Self.configureAudioSession()

    let config = RTCConfiguration()
    config.sdpSemantics = .unifiedPlan
    config.continualGatheringPolicy = .gatherOnce
    let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)

    guard let pc = Self.factory.peerConnection(with: config, constraints: constraints, delegate: self) else {
      state = .failed("peer connection")
      throw RealtimeError.peerConnection
    }
    peerConnection = pc

    let audioSource = Self.factory.audioSource(with: constraints)
    let track = Self.factory.audioTrack(with: audioSource, trackId: "eyezard-mic")
    pc.add(track, streamIds: ["eyezard"])
    localAudioTrack = track

    guard let channel = pc.dataChannel(forLabel: "oai-events", configuration: RTCDataChannelConfiguration()) else {
      state = .failed("data channel")
      throw RealtimeError.dataChannel
    }
    channel.delegate = self
    dataChannel = channel

    do {
      let offer = try await createOffer(pc, constraints: constraints)
      try await setLocalDescription(pc, offer)
      await waitForIceGathering(timeout: 2.0)
      let localSDP = pc.localDescription?.sdp ?? offer.sdp
      let answerSDP = try await postOffer(localSDP, clientSecret: clientSecret)
      try await setRemoteDescription(pc, RTCSessionDescription(type: .answer, sdp: answerSDP))
      Self.preferGlassesInput()
    } catch {
      state = .failed(error.localizedDescription)
      close(keepState: true)
      throw error
    }
  }

  func close(keepState: Bool = false) {
    dataChannel?.close()
    peerConnection?.close()
    dataChannel = nil
    peerConnection = nil
    localAudioTrack = nil
    lock.lock()
    pendingEvents.removeAll()
    let waiters = gatheringWaiters
    gatheringWaiters.removeAll()
    lock.unlock()
    waiters.forEach { $0.resume() }
    if !keepState, state != .idle { state = .closed }
  }

  // MARK: - Events

  /// Sends a client event. Events sent before the data channel opens are queued.
  func send(_ event: [String: Any]) {
    guard let data = try? JSONSerialization.data(withJSONObject: event) else { return }
    lock.lock()
    let channel = dataChannel
    let open = channel?.readyState == .open
    if !open { pendingEvents.append(data) }
    lock.unlock()
    if open, let channel {
      channel.sendData(RTCDataBuffer(data: data, isBinary: false))
    }
  }

  private func flushPendingEvents() {
    lock.lock()
    let queued = pendingEvents
    pendingEvents.removeAll()
    let channel = dataChannel
    lock.unlock()
    guard let channel else { return }
    for data in queued {
      channel.sendData(RTCDataBuffer(data: data, isBinary: false))
    }
  }

  // MARK: - Audio session

  /// Voice chat over Bluetooth HFP so the glasses' mic and speakers are used.
  private static func configureAudioSession() {
    let config = RTCAudioSessionConfiguration.webRTC()
    config.category = AVAudioSession.Category.playAndRecord.rawValue
    config.mode = AVAudioSession.Mode.voiceChat.rawValue
    config.categoryOptions = [.allowBluetoothHFP]
    RTCAudioSessionConfiguration.setWebRTC(config)
  }

  /// If the glasses are connected over HFP, make them the input explicitly.
  static func preferGlassesInput() {
    let session = RTCAudioSession.sharedInstance()
    let avSession = AVAudioSession.sharedInstance()
    guard let glasses = avSession.availableInputs?.first(where: { $0.portType == .bluetoothHFP }) else {
      log.info("No Bluetooth HFP input; using the default route")
      return
    }
    session.lockForConfiguration()
    defer { session.unlockForConfiguration() }
    do {
      try session.setPreferredInput(glasses)
      log.info("Preferred input: \(glasses.portName, privacy: .public)")
    } catch {
      log.error("setPreferredInput failed: \(error.localizedDescription, privacy: .public)")
    }
  }

  static var currentRouteDescription: String {
    let route = AVAudioSession.sharedInstance().currentRoute
    let input = route.inputs.first?.portName ?? "—"
    let output = route.outputs.first?.portName ?? "—"
    return "entrada: \(input) · saída: \(output)"
  }

  // MARK: - Signaling helpers

  private func createOffer(_ pc: RTCPeerConnection, constraints: RTCMediaConstraints) async throws -> RTCSessionDescription {
    try await withCheckedThrowingContinuation { continuation in
      pc.offer(for: constraints) { sdp, error in
        if let sdp {
          continuation.resume(returning: sdp)
        } else {
          continuation.resume(throwing: RealtimeError.sdp(error?.localizedDescription ?? "offer"))
        }
      }
    }
  }

  private func setLocalDescription(_ pc: RTCPeerConnection, _ sdp: RTCSessionDescription) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      pc.setLocalDescription(sdp) { error in
        if let error {
          continuation.resume(throwing: RealtimeError.sdp(error.localizedDescription))
        } else {
          continuation.resume()
        }
      }
    }
  }

  private func setRemoteDescription(_ pc: RTCPeerConnection, _ sdp: RTCSessionDescription) async throws {
    try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
      pc.setRemoteDescription(sdp) { error in
        if let error {
          continuation.resume(throwing: RealtimeError.sdp(error.localizedDescription))
        } else {
          continuation.resume()
        }
      }
    }
  }

  /// Waits for host candidates so they are part of the offer. Bounded, because
  /// OpenAI also accepts an offer without candidates.
  private func waitForIceGathering(timeout: TimeInterval) async {
    if peerConnection?.iceGatheringState == .complete { return }
    await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
      lock.lock()
      gatheringWaiters.append(continuation)
      lock.unlock()
      DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
        self?.resumeGatheringWaiters()
      }
    }
  }

  private func resumeGatheringWaiters() {
    lock.lock()
    let waiters = gatheringWaiters
    gatheringWaiters.removeAll()
    lock.unlock()
    waiters.forEach { $0.resume() }
  }

  private func postOffer(_ sdp: String, clientSecret: String) async throws -> String {
    var request = URLRequest(url: callsURL, timeoutInterval: 20)
    request.httpMethod = "POST"
    request.setValue("Bearer \(clientSecret)", forHTTPHeaderField: "Authorization")
    request.setValue("application/sdp", forHTTPHeaderField: "Content-Type")
    request.httpBody = Data(sdp.utf8)
    let (data, response) = try await URLSession.shared.data(for: request)
    let body = String(data: data, encoding: .utf8) ?? ""
    guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
      let code = (response as? HTTPURLResponse)?.statusCode ?? -1
      throw RealtimeError.http(code, String(body.prefix(300)))
    }
    return body
  }
}

// MARK: - RTCPeerConnectionDelegate

extension RealtimeClient: RTCPeerConnectionDelegate {
  func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
  func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
  func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
  func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
  func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
  func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
  func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

  func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {
    if newState == .complete { resumeGatheringWaiters() }
  }

  func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {
    switch newState {
    case .failed:
      state = .failed("ICE")
    case .disconnected:
      log.info("ICE disconnected")
    case .closed:
      if case .failed = state { return }
      state = .closed
    default:
      break
    }
  }
}

// MARK: - RTCDataChannelDelegate

extension RealtimeClient: RTCDataChannelDelegate {
  func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
    switch dataChannel.readyState {
    case .open:
      state = .connected
      flushPendingEvents()
    case .closed:
      if case .failed = state { return }
      if state != .idle { state = .closed }
    default:
      break
    }
  }

  func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
    guard let event = (try? JSONSerialization.jsonObject(with: buffer.data)) as? [String: Any] else { return }
    DispatchQueue.main.async { self.delegate?.realtimeClient(self, didReceive: event) }
  }
}
