import { createServer } from "node:http";
import { loadConfig, providerTarget } from "./config.js";
import { createHandler } from "./app.js";

const config = loadConfig();
const handler = createHandler(config);

const server = createServer((req, res) => {
  handler(req, res).catch((err) => {
    console.error(`[server] unhandled: ${err?.name}`);
    if (!res.headersSent) {
      res.writeHead(500, { "content-type": "application/json" });
    }
    res.end(JSON.stringify({ error: "internal" }));
  });
});

server.listen(config.port, () => {
  const ready = Boolean(providerTarget(config) && config.appSecret);
  console.log(`[server] eyezard token service on ${config.port} (provider=${config.provider}, configured=${ready}, model=${config.defaultModel})`);
});
