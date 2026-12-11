import { timingSafeEqual, createHash } from "node:crypto";
import { ALLOWED_MODELS, ALLOWED_VOICES, providerTarget } from "./config.js";

const MAX_BODY_BYTES = 4 * 1024;

function sendJson(res, status, body) {
  const payload = JSON.stringify(body);
  res.writeHead(status, {
    "content-type": "application/json; charset=utf-8",
    "cache-control": "no-store",
    "content-length": Buffer.byteLength(payload),
  });
  res.end(payload);
}

// Constant-time comparison that does not leak the secret's length.
export function secretMatches(provided, expected) {
  if (!expected || typeof provided !== "string" || provided.length === 0) return false;
  const a = createHash("sha256").update(provided).digest();
  const b = createHash("sha256").update(expected).digest();
  return timingSafeEqual(a, b);
}

function readJsonBody(req) {
  return new Promise((resolve, reject) => {
    let size = 0;
    const chunks = [];
    req.on("data", (chunk) => {
      size += chunk.length;
      if (size > MAX_BODY_BYTES) {
        reject(Object.assign(new Error("body too large"), { status: 413 }));
        req.destroy();
        return;
      }
      chunks.push(chunk);
    });
    req.on("end", () => {
      if (chunks.length === 0) return resolve({});
      try {
        resolve(JSON.parse(Buffer.concat(chunks).toString("utf8")));
      } catch {
        reject(Object.assign(new Error("invalid json"), { status: 400 }));
      }
    });
    req.on("error", reject);
  });
}

// Fixed-window limiter. The service has one caller (the owner's phone), so a
// global counter is enough to cap damage if the shared secret ever leaks.
export function createRateLimiter(limitPerMinute, now = () => Date.now()) {
  let windowStart = now();
  let count = 0;
  return () => {
    const t = now();
    if (t - windowStart >= 60_000) {
      windowStart = t;
      count = 0;
    }
    count += 1;
    return count <= limitPerMinute;
  };
}

export function buildSessionConfig(config, { model, voice }) {
  const isAzure = config.provider === "azure";
  const session = {
    type: "realtime",
    // Azure wants the deployment name here, OpenAI the model name.
    model: isAzure ? config.azureDeployments[model] : model,
    instructions: config.instructions,
    audio: {
      input: {
        noise_reduction: { type: "near_field" },
        turn_detection: { type: "semantic_vad", eagerness: "auto" },
      },
      output: { voice },
    },
  };
  if (config.transcribeModel) {
    session.audio.input.transcription = {
      model: config.transcribeModel,
      language: config.transcribeLanguage,
    };
  }
  // Azure's docs only show `session` in this request, so the TTL is sent to
  // OpenAI alone (Azure keeps its own default).
  if (isAzure) return { session };
  return {
    expires_after: { anchor: "created_at", seconds: config.tokenTtlSeconds },
    session,
  };
}

export function createHandler(config, { fetchImpl = globalThis.fetch, log = console } = {}) {
  const allow = createRateLimiter(config.rateLimitPerMinute);

  return async function handler(req, res) {
    const url = new URL(req.url, "http://localhost");

    if (req.method === "GET" && (url.pathname === "/" || url.pathname === "/health")) {
      return sendJson(res, 200, {
        ok: true,
        configured: Boolean(providerTarget(config) && config.appSecret),
        provider: config.provider,
      });
    }

    if (url.pathname !== "/api/token") {
      return sendJson(res, 404, { error: "not_found" });
    }
    if (req.method !== "POST") {
      res.setHeader("allow", "POST");
      return sendJson(res, 405, { error: "method_not_allowed" });
    }
    const target = providerTarget(config);
    if (!target || !config.appSecret) {
      return sendJson(res, 503, { error: "not_configured" });
    }
    if (!secretMatches(req.headers["x-eyezard-key"], config.appSecret)) {
      return sendJson(res, 401, { error: "unauthorized" });
    }
    if (!allow()) {
      return sendJson(res, 429, { error: "rate_limited" });
    }

    let body;
    try {
      body = await readJsonBody(req);
    } catch (err) {
      return sendJson(res, err.status || 400, { error: "bad_request" });
    }

    const model = body.model ?? config.defaultModel;
    const voice = body.voice ?? config.defaultVoice;
    if (!ALLOWED_MODELS.includes(model)) {
      return sendJson(res, 400, { error: "model_not_allowed", allowed: ALLOWED_MODELS });
    }
    if (!ALLOWED_VOICES.includes(voice)) {
      return sendJson(res, 400, { error: "voice_not_allowed", allowed: ALLOWED_VOICES });
    }

    let upstream;
    try {
      upstream = await fetchImpl(target.clientSecretsUrl, {
        method: "POST",
        headers: { ...target.headers, "content-type": "application/json" },
        body: JSON.stringify(buildSessionConfig(config, { model, voice })),
        signal: AbortSignal.timeout(15_000),
      });
    } catch (err) {
      log.error(`[token] upstream request failed: ${err.name}`);
      return sendJson(res, 502, { error: "upstream_unreachable" });
    }

    let data;
    try {
      data = await upstream.json();
    } catch {
      data = null;
    }

    if (!upstream.ok || !data || typeof data.value !== "string") {
      // Log the provider's error message (never the key) so failures are debuggable
      // from the App Service log stream.
      const message = data?.error?.message ?? "no body";
      log.error(`[token] upstream ${upstream.status}: ${message}`);
      return sendJson(res, 502, { error: "upstream_error", status: upstream.status, message });
    }

    return sendJson(res, 200, {
      value: data.value,
      expires_at: data.expires_at,
      model,
      voice,
      provider: config.provider,
      calls_url: target.callsUrl,
    });
  };
}
