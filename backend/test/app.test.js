import { test } from "node:test";
import assert from "node:assert/strict";
import { createServer } from "node:http";
import { createHandler, createRateLimiter, secretMatches, buildSessionConfig } from "../src/app.js";
import { loadConfig } from "../src/config.js";

const quietLog = { error() {}, log() {} };

function baseConfig(overrides = {}) {
  return {
    ...loadConfig({ OPENAI_API_KEY: "sk-test", EYEZARD_APP_SECRET: "s3cret" }),
    ...overrides,
  };
}

async function withServer(config, fetchImpl, fn) {
  const server = createServer(createHandler(config, { fetchImpl, log: quietLog }));
  await new Promise((r) => server.listen(0, r));
  const { port } = server.address();
  try {
    await fn(`http://127.0.0.1:${port}`);
  } finally {
    await new Promise((r) => server.close(r));
  }
}

function okFetch(calls) {
  return async (url, init) => {
    calls.push({ url, init });
    return new Response(JSON.stringify({ value: "ek_123", expires_at: 999 }), { status: 200 });
  };
}

test("health reports configuration without revealing secrets", async () => {
  await withServer(baseConfig(), okFetch([]), async (base) => {
    const res = await fetch(`${base}/health`);
    assert.equal(res.status, 200);
    const body = await res.json();
    assert.deepEqual(body, { ok: true, configured: true, provider: "openai" });
  });
});

test("rejects requests without the shared secret", async () => {
  const calls = [];
  await withServer(baseConfig(), okFetch(calls), async (base) => {
    const res = await fetch(`${base}/api/token`, { method: "POST" });
    assert.equal(res.status, 401);
    const wrong = await fetch(`${base}/api/token`, { method: "POST", headers: { "x-eyezard-key": "nope" } });
    assert.equal(wrong.status, 401);
  });
  assert.equal(calls.length, 0);
});

test("returns 503 when not configured", async () => {
  await withServer(baseConfig({ openaiApiKey: "" }), okFetch([]), async (base) => {
    const res = await fetch(`${base}/api/token`, { method: "POST", headers: { "x-eyezard-key": "s3cret" } });
    assert.equal(res.status, 503);
  });
});

test("mints a client secret with the default model", async () => {
  const calls = [];
  await withServer(baseConfig(), okFetch(calls), async (base) => {
    const res = await fetch(`${base}/api/token`, { method: "POST", headers: { "x-eyezard-key": "s3cret" } });
    assert.equal(res.status, 200);
    const body = await res.json();
    assert.equal(body.value, "ek_123");
    assert.equal(body.model, "gpt-realtime-2.1-mini");
  });
  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, "https://api.openai.com/v1/realtime/client_secrets");
  assert.equal(calls[0].init.headers.authorization, "Bearer sk-test");
  const sent = JSON.parse(calls[0].init.body);
  assert.equal(sent.session.type, "realtime");
  assert.equal(sent.session.model, "gpt-realtime-2.1-mini");
  assert.equal(sent.session.audio.output.voice, "marin");
});

test("accepts the full model and rejects unknown ones", async () => {
  const calls = [];
  await withServer(baseConfig(), okFetch(calls), async (base) => {
    const headers = { "x-eyezard-key": "s3cret", "content-type": "application/json" };
    const ok = await fetch(`${base}/api/token`, { method: "POST", headers, body: JSON.stringify({ model: "gpt-realtime-2.1" }) });
    assert.equal(ok.status, 200);
    assert.equal((await ok.json()).model, "gpt-realtime-2.1");
    const bad = await fetch(`${base}/api/token`, { method: "POST", headers, body: JSON.stringify({ model: "gpt-4o" }) });
    assert.equal(bad.status, 400);
  });
  assert.equal(calls.length, 1);
});

test("maps upstream errors to 502 with OpenAI's message", async () => {
  const failing = async () =>
    new Response(JSON.stringify({ error: { message: "Invalid model" } }), { status: 400 });
  await withServer(baseConfig(), failing, async (base) => {
    const res = await fetch(`${base}/api/token`, { method: "POST", headers: { "x-eyezard-key": "s3cret" } });
    assert.equal(res.status, 502);
    const body = await res.json();
    assert.equal(body.message, "Invalid model");
    assert.equal(body.status, 400);
  });
});

test("rate limiter resets each minute", () => {
  let t = 0;
  const allow = createRateLimiter(2, () => t);
  assert.equal(allow(), true);
  assert.equal(allow(), true);
  assert.equal(allow(), false);
  t = 60_000;
  assert.equal(allow(), true);
});

test("secret comparison", () => {
  assert.equal(secretMatches("abc", "abc"), true);
  assert.equal(secretMatches("abcd", "abc"), false);
  assert.equal(secretMatches(undefined, "abc"), false);
  assert.equal(secretMatches("abc", ""), false);
});

test("transcription can be turned off", () => {
  const cfg = loadConfig({ TRANSCRIBE_MODEL: "off" });
  const body = buildSessionConfig(cfg, { model: "gpt-realtime-2.1-mini", voice: "marin" });
  assert.equal(body.session.audio.input.transcription, undefined);
});

function azureConfig(env = {}) {
  return loadConfig({
    REALTIME_PROVIDER: "azure",
    AZURE_OPENAI_ENDPOINT: "https://eyezard-ai.openai.azure.com/openai/v1/",
    AZURE_OPENAI_API_KEY: "az-test",
    EYEZARD_APP_SECRET: "s3cret",
    ...env,
  });
}

test("azure provider mints against the resource with the deployment name", async () => {
  const calls = [];
  const config = azureConfig({ AZURE_DEPLOYMENT_FULL: "realtime-full" });
  await withServer(config, okFetch(calls), async (base) => {
    const res = await fetch(`${base}/api/token`, {
      method: "POST",
      headers: { "x-eyezard-key": "s3cret", "content-type": "application/json" },
      body: JSON.stringify({ model: "gpt-realtime-2.1" }),
    });
    assert.equal(res.status, 200);
    const body = await res.json();
    assert.equal(body.calls_url, "https://eyezard-ai.openai.azure.com/openai/v1/realtime/calls");
    assert.equal(body.model, "gpt-realtime-2.1");
    assert.equal(body.provider, "azure");
  });
  assert.equal(calls.length, 1);
  assert.equal(calls[0].url, "https://eyezard-ai.openai.azure.com/openai/v1/realtime/client_secrets");
  assert.equal(calls[0].init.headers["api-key"], "az-test");
  assert.equal(calls[0].init.headers.authorization, undefined);
  const sent = JSON.parse(calls[0].init.body);
  assert.equal(sent.session.model, "realtime-full");
  assert.equal(sent.expires_after, undefined);
  assert.equal(sent.session.audio.input.transcription, undefined);
});

test("azure provider is not configured without endpoint and key", async () => {
  const config = azureConfig({ AZURE_OPENAI_API_KEY: "" });
  await withServer(config, okFetch([]), async (base) => {
    const health = await (await fetch(`${base}/health`)).json();
    assert.equal(health.configured, false);
    const res = await fetch(`${base}/api/token`, {
      method: "POST",
      headers: { "x-eyezard-key": "s3cret" },
    });
    assert.equal(res.status, 503);
  });
  assert.equal(azureConfig({ AZURE_OPENAI_ENDPOINT: "http://insecure.example" }).azureEndpoint, "");
});

test("openai provider returns the openai calls url", async () => {
  await withServer(baseConfig(), okFetch([]), async (base) => {
    const res = await fetch(`${base}/api/token`, {
      method: "POST",
      headers: { "x-eyezard-key": "s3cret" },
    });
    const body = await res.json();
    assert.equal(body.calls_url, "https://api.openai.com/v1/realtime/calls");
    assert.equal(body.provider, "openai");
  });
});
