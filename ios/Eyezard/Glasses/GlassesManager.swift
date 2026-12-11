import Foundation
import MWDATCamera
import MWDATCore

enum GlassesError: LocalizedError {
  case notRegistered
  case noSession
  case cameraPermission
  case cameraUnavailable
  case stream(String)
  case timeout

  var errorDescription: String? {
    switch self {
    case .notRegistered: return "O app ainda não está conectado aos óculos pelo Meta AI."
    case .noSession: return "Os óculos não estão com uma sessão ativa."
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

  /// Called on the main actor when the glasses pause, resume or end the session.
  var onSessionEvent: ((SessionEvent) -> Void)?

  private let wearables: any WearablesInterface
  private var session: DeviceSession?
  private var selector: AutoDeviceSelector?
  private var sessionTask: Task<Void, Never>?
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

  /// Starts a device session. It carries no stream of its own; we use it to
  /// learn when the user taps (pause) or folds the glasses (stop), and to
  /// attach the camera on demand.
  func startSession() {
    guard isRegistered, session == nil else { return }
    do {
      let selector = AutoDeviceSelector(wearables: wearables)
      let session = try wearables.createSession(deviceSelector: selector)
      self.selector = selector
      self.session = session
      observe(session)
      try session.start()
    } catch {
      lastError = String(describing: error)
      session = nil
      selector = nil
      sessionState = nil
    }
  }

  func stopSession() {
    sessionTask?.cancel()
    sessionTask = nil
    session?.stop()
    session = nil
    selector = nil
    sessionState = nil
  }

  private func observe(_ session: DeviceSession) {
    let states = session.stateStream()
    sessionTask?.cancel()
    sessionTask = Task { [weak self] in
      var wasPaused = false
      for await state in states {
        guard let self, !Task.isCancelled else { return }
        self.sessionState = state
        switch state {
        case .paused:
          wasPaused = true
          self.onSessionEvent?(.paused)
        case .started:
          if wasPaused {
            wasPaused = false
            self.onSessionEvent?(.resumed)
          }
        case .stopped:
          self.session = nil
          self.selector = nil
          self.onSessionEvent?(.stopped)
          return
        default:
          break
        }
      }
    }
  }

  // MARK: - Photo

  /// Takes one JPEG with the glasses' camera: attaches a camera to the running
  /// session, waits for the stream, captures, then detaches the camera.
  func capturePhoto(timeout: TimeInterval = 15) async throws -> Data {
    guard isRegistered else { throw GlassesError.notRegistered }
    guard let session, session.state == .started else { throw GlassesError.noSession }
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
