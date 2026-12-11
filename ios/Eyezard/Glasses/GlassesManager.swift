import Foundation
import MWDATCamera
import MWDATCore

enum GlassesError: LocalizedError {
  case notRegistered
  case noSession
  case noDevice
  case paused
  case session(String)
  case sessionTimeout(String)
  case cameraPermission
  case cameraUnavailable
  case stream(String)
  case timeout

  var errorDescription: String? {
    switch self {
    case .notRegistered: return "O app ainda não está conectado aos óculos pelo Meta AI."
    case .noSession: return "Os óculos não estão com uma sessão ativa."
    case .noDevice: return "Nenhum par de óculos aparece no Meta AI. Confira se estão ligados, abertos e perto do iPhone."
    case .paused: return "Os óculos estão em pausa. Toque neles para retomar e tente de novo."
    case .session(let detail): return detail
    case .sessionTimeout(let state): return "Os óculos não abriram a sessão a tempo (estado: \(state)). Confira se estão ligados, abertos e perto do iPhone."
    case .cameraPermission: return "A câmera dos óculos ainda não foi liberada para o Eyezard."
    case .cameraUnavailable: return "Não consegui ligar a câmera dos óculos."
    case .stream(let detail): return "Erro na câmera dos óculos: \(detail)"
    case .timeout: return "A foto dos óculos demorou demais."
    }
  }
}

/// Wraps the Meta Wearables Device Access Toolkit: registration with Meta AI,
/// the device session (whose pause/stop we use as tap and hinge signals) and
/// on-demand photo capture.
@MainActor
final class GlassesManager: ObservableObject {
  /// What Meta AI has to update before the glasses accept a session.
  enum PendingUpdate {
    case glassesApp
    case firmware
  }

  enum SessionEvent {
    case paused
    case resumed
    case stopped
  }

  @Published private(set) var registrationState: RegistrationState
  @Published private(set) var deviceCount: Int
  @Published private(set) var sessionState: DeviceSessionState?
  @Published private(set) var cameraGranted = false
  @Published var lastError: String?
  /// Why the last device session failed, in Portuguese, for the glasses card.
  @Published private(set) var sessionProblem: String?
  /// Set when the glasses refuse sessions until Meta AI updates them.
  @Published private(set) var pendingUpdate: PendingUpdate?

  /// Called on the main actor when the glasses pause, resume or end the session.
  var onSessionEvent: ((SessionEvent) -> Void)?
  /// Called on the main actor with a new session problem, for the transcript.
  var onSessionProblem: ((String) -> Void)?

  private let wearables: any WearablesInterface
  private var session: DeviceSession?
  private var selector: SpecificDeviceSelector?
  private var sessionTask: Task<Void, Never>?
  private var errorTask: Task<Void, Never>?
  /// True once the current session has reached .started. A stop before that is
  /// a failed start, not the user folding the glasses.
  private var sessionReachedStart = false
  private var observers: [Task<Void, Never>] = []

  init() {
    let wearables = Wearables.shared
    self.wearables = wearables
    registrationState = wearables.registrationState
    deviceCount = wearables.devices.count

    observers.append(Task { [weak self] in
      for await state in wearables.registrationStateStream() {
        guard let self else { return }
        self.registrationState = state
        if state == .registered { await self.refreshCameraPermission() }
      }
    })
    observers.append(Task { [weak self] in
      for await devices in wearables.devicesStream() {
        self?.deviceCount = devices.count
      }
    })
  }

  deinit {
    observers.forEach { $0.cancel() }
    sessionTask?.cancel()
    errorTask?.cancel()
  }

  var isRegistered: Bool { registrationState == .registered }
  var hasActiveSession: Bool { session != nil && sessionState == .started }

  // MARK: - Registration

  func connect() async {
    do {
      try await wearables.startRegistration()
    } catch {
      lastError = String(describing: error)
    }
  }

  func disconnect() async {
    stopSession()
    do {
      try await wearables.startUnregistration()
    } catch {
      lastError = String(describing: error)
    }
  }

  /// Meta AI calls back through the eyezard:// URL scheme.
  func handleCallback(_ url: URL) async {
    guard
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      components.queryItems?.contains(where: { $0.name == "metaWearablesAction" }) == true
    else { return }
    do {
      _ = try await wearables.handleUrl(url)
    } catch {
      lastError = String(describing: error)
    }
  }

  // MARK: - Camera permission

  func refreshCameraPermission() async {
    guard isRegistered else { cameraGranted = false; return }
    do {
      cameraGranted = try await wearables.checkPermissionStatus(.camera) == .granted
    } catch {
      cameraGranted = false
    }
  }

  /// Opens Meta AI so the user can allow the camera. Only call from a button.
  func requestCameraPermission() async {
    do {
      cameraGranted = try await wearables.requestPermission(.camera) == .granted
    } catch {
      lastError = String(describing: error)
    }
  }

  // MARK: - Device session

  /// Starts a device session on a named pair of glasses. It carries no stream
  /// of its own; we use it to learn when the user taps (pause) or folds the
  /// glasses (stop), and to attach the camera on demand.
  ///
  /// The pair is named with SpecificDeviceSelector because AutoDeviceSelector
  /// fills its device asynchronously, so one built at the moment of the call is
  /// often empty and the session never starts (Meta's BirdSpotter sample notes
  /// the same race). Failures arrive on errorStream, not from start().
  func startSession() {
    guard isRegistered, session == nil else { return }
    guard let device = preferredDeviceIdentifier() else {
      report(GlassesError.noDevice.localizedDescription)
      return
    }
    sessionProblem = nil
    if wearables.deviceForIdentifier(device)?.compatibility() == .deviceUpdateRequired {
      pendingUpdate = .firmware
      report("Os óculos precisam de uma atualização de software. Toque em Atualizar para abrir no Meta AI.")
      return
    }
    do {
      let selector = SpecificDeviceSelector(device: device)
      let session = try wearables.createSession(deviceSelector: selector)
      self.selector = selector
      self.session = session
      sessionReachedStart = false
      observe(session)
      try session.start()
    } catch {
      note(error)
      teardown()
    }
  }

  /// Opens the Meta AI screen that installs what the glasses asked for.
  func openPendingUpdate() async {
    do {
      switch pendingUpdate ?? .glassesApp {
      case .firmware: try await wearables.openFirmwareUpdate()
      case .glassesApp: try await wearables.openDATGlassesAppUpdate()
      }
      // Whatever happens in Meta AI, the next session start checks again.
      pendingUpdate = nil
      sessionProblem = nil
    } catch {
      lastError = "Não consegui abrir a atualização no Meta AI: \(error.localizedDescription)"
    }
  }

  func stopSession() {
    session?.stop()
    teardown()
  }

  private func teardown() {
    sessionTask?.cancel()
    sessionTask = nil
    errorTask?.cancel()
    errorTask = nil
    session = nil
    selector = nil
    sessionState = nil
    sessionReachedStart = false
  }

  /// The paired glasses most likely to answer: connected and worn first.
  private func preferredDeviceIdentifier() -> DeviceIdentifier? {
    func rank(_ device: Device) -> Int {
      if device.linkState == .connected && device.donState == .donned { return 0 }
      if device.linkState == .connected { return 1 }
      if device.compatibility() == .compatible { return 2 }
      return 3
    }
    let devices = wearables.devices.compactMap { wearables.deviceForIdentifier($0) }
    return devices.min { rank($0) < rank($1) }?.identifier
  }

  private func note(_ error: Error) {
    if let error = error as? DeviceSessionError, error == .datAppOnTheGlassesUpdateRequired {
      pendingUpdate = .glassesApp
    }
    report(Self.describe(error))
  }

  private func report(_ message: String) {
    guard message != sessionProblem else { return }
    sessionProblem = message
    onSessionProblem?(message)
  }

  private func observe(_ session: DeviceSession) {
    let states = session.stateStream()
    let errors = session.errorStream()
    sessionTask?.cancel()
    errorTask?.cancel()
    sessionTask = Task { [weak self] in
      var wasPaused = false
      for await state in states {
        guard let self, !Task.isCancelled, self.session === session else { return }
        self.sessionState = state
        switch state {
        case .paused:
          wasPaused = true
          self.onSessionEvent?(.paused)
        case .started:
          self.sessionReachedStart = true
          self.sessionProblem = nil
          if wasPaused {
            wasPaused = false
            self.onSessionEvent?(.resumed)
          }
        case .stopped:
          let wasStarted = self.sessionReachedStart
          self.errorTask?.cancel()
          self.errorTask = nil
          self.session = nil
          self.selector = nil
          self.sessionReachedStart = false
          if wasStarted {
            self.onSessionEvent?(.stopped)
          } else if self.sessionProblem == nil {
            self.report("Os óculos encerraram a sessão antes de abrir.")
          }
          return
        default:
          break
        }
      }
    }
    errorTask = Task { [weak self] in
      for await error in errors {
        guard let self, !Task.isCancelled, self.session === session else { return }
        // A compatibility warning only; the session carries on (SDK changelog).
        if error == .dwaOutOfStuRange { continue }
        self.note(error)
      }
    }
  }

  /// Returns a started session, starting or restarting one if needed, and
  /// waits for the glasses to answer.
  private func readySession(timeout: TimeInterval = 12) async throws -> DeviceSession {
    if let session {
      switch session.state {
      case .started:
        return session
      case .paused:
        throw GlassesError.paused
      case .stopping, .stopped:
        teardown()
      default:
        // Stuck in idle/starting after an error: start over on a fresh session.
        if sessionProblem != nil { stopSession() }
      }
    }
    if session == nil {
      startSession()
      guard session != nil else {
        throw sessionProblem.map(GlassesError.session) ?? GlassesError.noSession
      }
    }
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      try await Task.sleep(nanoseconds: 200_000_000)
      guard let current = session else {
        throw sessionProblem.map(GlassesError.session) ?? GlassesError.noSession
      }
      switch current.state {
      case .started: return current
      case .paused: throw GlassesError.paused
      default: break
      }
      if let problem = sessionProblem { throw GlassesError.session(problem) }
    }
    throw GlassesError.sessionTimeout(session?.state.description ?? "sem sessão")
  }

  /// Turns an SDK error into a short Portuguese sentence, keeping the SDK's
  /// own name for it so a screenshot is enough to diagnose.
  private static func describe(_ error: Error) -> String {
    guard let error = error as? DeviceSessionError else {
      return "Erro na sessão dos óculos: \(error.localizedDescription)"
    }
    let code = String(describing: error)
    let text: String
    switch error {
    case .noEligibleDevice:
      text = "Nenhum par de óculos disponível para a sessão. Confira se estão ligados, abertos e perto do iPhone."
    case .notRegistered:
      text = "O app não está conectado aos óculos pelo Meta AI."
    case .datAppOnTheGlassesUpdateRequired:
      text = "O módulo de apps dos óculos precisa de uma atualização. Toque em Atualizar para abrir no Meta AI."
    case .insufficientSDKVersion:
      text = "Esta versão do Eyezard ficou velha para os óculos. Precisa de um build novo."
    case .thermalCritical, .thermalEmergency:
      text = "Os óculos estão quentes demais para usar a câmera agora."
    case .batteryCritical, .peakPowerShutdown:
      text = "A bateria dos óculos está baixa demais para a câmera."
    case .dwaOutOfStuRange:
      text = "Os óculos sugerem uma atualização, mas seguem funcionando."
    default:
      text = "Os óculos recusaram a sessão."
    }
    return "\(text) (\(code))"
  }

  // MARK: - Photo

  /// Takes one JPEG with the glasses' camera: attaches a camera to the running
  /// session, waits for the stream, captures, then detaches the camera.
  func capturePhoto(timeout: TimeInterval = 15) async throws -> Data {
    guard isRegistered else { throw GlassesError.notRegistered }
    let session = try await readySession()
    let status = try await wearables.checkPermissionStatus(.camera)
    guard status == .granted else {
      cameraGranted = false
      throw GlassesError.cameraPermission
    }
    cameraGranted = true

    let config = StreamConfiguration(videoCodec: .raw, resolution: .medium, frameRate: 15)
    guard let camera = try session.addCamera(config: config) else {
      throw GlassesError.cameraUnavailable
    }
    let stream = camera.stream
    let tokens = ListenerTokenBag()
    defer {
      tokens.clear()
      camera.stop()
    }

    let waiter = PhotoWaiter()
    return try await withCheckedThrowingContinuation { continuation in
      waiter.install(continuation)
      stream.photoDataPublisher.listen { photo in
        waiter.finish(.success(photo.data))
      }.store(in: tokens)
      stream.errorPublisher.listen { error in
        waiter.finish(.failure(GlassesError.stream(String(describing: error))))
      }.store(in: tokens)
      stream.statePublisher.listen { state in
        guard state == .streaming, waiter.markCaptureRequested() else { return }
        // Give auto-exposure a moment before taking the picture.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
          if !stream.capturePhoto(format: .jpeg) {
            waiter.finish(.failure(GlassesError.cameraUnavailable))
          }
        }
      }.store(in: tokens)
      stream.start()
      DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
        waiter.finish(.failure(GlassesError.timeout))
      }
    }
  }
}

/// Resumes a continuation exactly once, from any thread.
private final class PhotoWaiter: @unchecked Sendable {
  private let lock = NSLock()
  private var continuation: CheckedContinuation<Data, Error>?
  private var captureRequested = false

  func install(_ continuation: CheckedContinuation<Data, Error>) {
    lock.lock()
    self.continuation = continuation
    lock.unlock()
  }

  /// Returns true only the first time, so we capture a single photo.
  func markCaptureRequested() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if captureRequested { return false }
    captureRequested = true
    return true
  }

  func finish(_ result: Result<Data, Error>) {
    lock.lock()
    let continuation = self.continuation
    self.continuation = nil
    lock.unlock()
    continuation?.resume(with: result)
  }
}
