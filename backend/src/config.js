// Runtime configuration, read from environment variables (Azure App Settings).
// Nothing here has a secret default: the service refuses to mint tokens until
// OPENAI_API_KEY and EYEZARD_APP_SECRET are set.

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

export function loadConfig(env = process.env) {
  const defaultModel = ALLOWED_MODELS.includes(env.DEFAULT_MODEL) ? env.DEFAULT_MODEL : ALLOWED_MODELS[0];
  const defaultVoice = ALLOWED_VOICES.includes(env.DEFAULT_VOICE) ? env.DEFAULT_VOICE : "marin";
  return {
    port: Number.parseInt(env.PORT || "8080", 10),
    openaiApiKey: env.OPENAI_API_KEY || "",
    openaiBaseUrl: (env.OPENAI_BASE_URL || "https://api.openai.com/v1").replace(/\/+$/, ""),
    appSecret: env.EYEZARD_APP_SECRET || "",
    defaultModel,
    defaultVoice,
    instructions: env.EYEZARD_INSTRUCTIONS || DEFAULT_INSTRUCTIONS,
    transcribeModel: env.TRANSCRIBE_MODEL === "off" ? null : (env.TRANSCRIBE_MODEL || "gpt-4o-mini-transcribe"),
    transcribeLanguage: env.TRANSCRIBE_LANGUAGE || "pt",
    tokenTtlSeconds: intFromEnv("TOKEN_TTL_SECONDS", 120, 10, 7200),
    rateLimitPerMinute: intFromEnv("RATE_LIMIT_PER_MINUTE", 20, 1, 1000),
  };
}
