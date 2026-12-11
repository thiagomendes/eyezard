// Runtime configuration, read from environment variables (Azure App Settings).
// Nothing here has a secret default: the service refuses to mint tokens until
// the provider's key and EYEZARD_APP_SECRET are set.
//
// REALTIME_PROVIDER picks where the model runs:
//   openai (default): OpenAI directly, with OPENAI_API_KEY.
//   azure: an Azure OpenAI / Foundry resource, with AZURE_OPENAI_ENDPOINT and
//          AZURE_OPENAI_API_KEY. Model names map to deployment names.

export const ALLOWED_MODELS = ["gpt-realtime-2.1-mini", "gpt-realtime-2.1"];
export const ALLOWED_VOICES = [
  "marin", "cedar", "alloy", "ash", "ballad", "coral", "echo", "sage", "shimmer", "verse",
];

const DEFAULT_INSTRUCTIONS = [
  "Você é o Eyezard, um assistente de voz que roda nos óculos Ray-Ban Meta do usuário.",
  "Fale português do Brasil, de forma natural, curta e direta: o usuário está ouvindo, não lendo.",
  "Responda em uma ou duas frases, a menos que peçam mais detalhes.",
  "Quando o usuário perguntar o que está vendo, ou algo que dependa do que está à frente dele,",
  "chame a ferramenta look_through_glasses e descreva o que a imagem mostra.",
  "Se a ferramenta disser que a câmera não está disponível, explique isso em uma frase.",
].join(" ");

function intFromEnv(name, fallback, min, max) {
  const raw = process.env[name];
  if (raw === undefined || raw === "") return fallback;
  const n = Number.parseInt(raw, 10);
  if (!Number.isFinite(n)) return fallback;
  return Math.min(max, Math.max(min, n));
}

function cleanEndpoint(raw) {
  if (!raw) return "";
  const trimmed = raw.trim().replace(/\/+$/, "").replace(/\/openai(\/v1)?$/, "");
  return trimmed.startsWith("https://") ? trimmed : "";
}

export function loadConfig(env = process.env) {
  const provider = env.REALTIME_PROVIDER === "azure" ? "azure" : "openai";
  const defaultModel = ALLOWED_MODELS.includes(env.DEFAULT_MODEL) ? env.DEFAULT_MODEL : ALLOWED_MODELS[0];
  const defaultVoice = ALLOWED_VOICES.includes(env.DEFAULT_VOICE) ? env.DEFAULT_VOICE : "marin";
  // On Azure, transcription needs its own deployment, so it stays off unless
  // TRANSCRIBE_MODEL names one.
  const transcribeDefault = provider === "azure" ? "off" : "gpt-4o-mini-transcribe";
  const transcribeRaw = env.TRANSCRIBE_MODEL || transcribeDefault;
  return {
    provider,
    // A number on Linux and in containers. On Windows App Service PORT is a
    // named pipe, which node's listen() also accepts as a string.
    port: /^\d+$/.test(env.PORT || "") ? Number(env.PORT) : (env.PORT || 8080),
    openaiApiKey: env.OPENAI_API_KEY || "",
    openaiBaseUrl: (env.OPENAI_BASE_URL || "https://api.openai.com/v1").replace(/\/+$/, ""),
    azureEndpoint: cleanEndpoint(env.AZURE_OPENAI_ENDPOINT),
    azureApiKey: env.AZURE_OPENAI_API_KEY || "",
    azureDeployments: {
      "gpt-realtime-2.1-mini": env.AZURE_DEPLOYMENT_MINI || "gpt-realtime-2.1-mini",
      "gpt-realtime-2.1": env.AZURE_DEPLOYMENT_FULL || "gpt-realtime-2.1",
    },
    appSecret: env.EYEZARD_APP_SECRET || "",
    defaultModel,
    defaultVoice,
    instructions: env.EYEZARD_INSTRUCTIONS || DEFAULT_INSTRUCTIONS,
    transcribeModel: transcribeRaw === "off" ? null : transcribeRaw,
    transcribeLanguage: env.TRANSCRIBE_LANGUAGE || "pt",
    tokenTtlSeconds: intFromEnv("TOKEN_TTL_SECONDS", 120, 10, 7200),
    rateLimitPerMinute: intFromEnv("RATE_LIMIT_PER_MINUTE", 20, 1, 1000),
  };
}

// Where the token is minted, which key signs the request, and where the phone
// sends its WebRTC offer. Returns null while the provider is not configured.
export function providerTarget(config) {
  if (config.provider === "azure") {
    if (!config.azureEndpoint || !config.azureApiKey) return null;
    const base = `${config.azureEndpoint}/openai/v1`;
    return {
      clientSecretsUrl: `${base}/realtime/client_secrets`,
      callsUrl: `${base}/realtime/calls`,
      headers: { "api-key": config.azureApiKey },
    };
  }
  if (!config.openaiApiKey) return null;
  return {
    clientSecretsUrl: `${config.openaiBaseUrl}/realtime/client_secrets`,
    callsUrl: `${config.openaiBaseUrl}/realtime/calls`,
    headers: { authorization: `Bearer ${config.openaiApiKey}` },
  };
}
