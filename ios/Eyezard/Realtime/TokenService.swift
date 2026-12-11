import Foundation

struct RealtimeToken: Decodable {
  let value: String
  let model: String
  /// Where to send the WebRTC offer. The backend sets it because it depends on
  /// the provider (OpenAI directly or an Azure resource).
  let callsURL: URL?

  enum CodingKeys: String, CodingKey {
    case value, model
    case callsURL = "calls_url"
  }
}

enum TokenError: LocalizedError {
  case notConfigured
  case http(Int, String)
  case badResponse

  var errorDescription: String? {
    switch self {
    case .notConfigured:
      return "Configure o endereço do backend e o segredo do app nos ajustes."
    case .http(401, _):
      return "O backend recusou o segredo do app. Confira se é o mesmo da Azure."
    case .http(503, _):
      return "O backend está sem a chave da OpenAI ou da Azure, ou sem o segredo configurado."
    case .http(let code, let message):
      return "O backend respondeu \(code): \(message)"
    case .badResponse:
      return "Resposta inesperada do backend."
    }
  }
}

/// Asks the Eyezard backend for a short-lived OpenAI Realtime client secret.
/// The real OpenAI API key never reaches the phone.
struct TokenService {
  let url: URL
  let appSecret: String

  func fetchToken(model: String, voice: String) async throws -> RealtimeToken {
    var request = URLRequest(url: url, timeoutInterval: 20)
    request.httpMethod = "POST"
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(appSecret, forHTTPHeaderField: "x-eyezard-key")
    request.httpBody = try JSONSerialization.data(withJSONObject: ["model": model, "voice": voice])

    let (data, response) = try await URLSession.shared.data(for: request)
    guard let http = response as? HTTPURLResponse else { throw TokenError.badResponse }
    guard http.statusCode == 200 else {
      let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
      let message = (body?["message"] as? String) ?? (body?["error"] as? String) ?? ""
      throw TokenError.http(http.statusCode, message)
    }
    do {
      return try JSONDecoder().decode(RealtimeToken.self, from: data)
    } catch {
      throw TokenError.badResponse
    }
  }
}
