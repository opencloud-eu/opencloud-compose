// Mistral services for the typst-editor (ai/llm-gateway.yml): a door to
// Mistral's own API for what the LLM gateway cannot translate. Today that is
// one service: a request the model may research on the web for (Mistral's
// conversations API with its built-in web search).
//
// The browser talks to it with Mistral's SDK and in Mistral's format; this
// service decides what passes:
//   - only the endpoints listed in ROUTES, everything else is 404
//   - the model, the tools and the reasoning effort come from the server's
//     configuration, never from the request
//   - nothing is stored at Mistral (store: false)
//   - the provider key is added here; the caller has to present the gateway
//     key, which the OpenCloud proxy fills in for logged-in users
// The answer is handed back as it arrives (server-sent events included), and a
// request the browser gives up is given up at Mistral as well.
//
// No dependencies: Node's own http server and fetch. Bodies are never logged.
import {createHash, timingSafeEqual} from 'node:crypto';
import {createServer} from 'node:http';

const env = process.env;
const PORT = Number(env.PORT || 8080);
// The OpenCloud proxy forwards the path unchanged.
const PREFIX = (env.SERVICE_ROOT_PATH ?? '/llm/mistral').replace(/\/+$/, '');
const UPSTREAM = (env.MISTRAL_API_BASE || 'https://api.mistral.ai').replace(/\/+$/, '');
const GATEWAY_KEY = env.GATEWAY_KEY ?? '';
const MISTRAL_KEY = env.MISTRAL_API_KEY ?? '';
const MODEL = env.MISTRAL_MODEL || 'mistral-large-latest';
const EFFORT = env.MISTRAL_EFFORT ?? '';
const WEB_SEARCH = !/^(|false|0|no|off)$/i.test((env.MISTRAL_WEB_SEARCH ?? 'true').trim());
// Upper limits: tokens of an answer, bytes of a request (images go along as Base64).
const MAX_TOKENS = Number(env.MISTRAL_MAX_TOKENS || 16384);
const MAX_BODY = Number(env.MAX_BODY_BYTES || 40 * 1024 * 1024);

/** What this service offers with the present configuration. */
const services = MISTRAL_KEY && WEB_SEARCH ? ['web_search'] : [];

class Refusal extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

/**
 * The request for Mistral's conversations API: what the caller may choose is
 * copied field by field, the rest is set here.
 */
function conversationRequest(input) {
  if (!input || typeof input !== 'object' || Array.isArray(input)) throw new Refusal(400, 'request body must be a JSON object');
  const {inputs, instructions, stream, completion_args: args} = input;
  if (typeof inputs !== 'string' && !Array.isArray(inputs)) throw new Refusal(400, 'inputs must be a string or a list');
  const completion = {};
  if (args && typeof args === 'object') {
    if (Number.isFinite(args.max_tokens)) completion.max_tokens = Math.max(1, Math.min(Math.floor(args.max_tokens), MAX_TOKENS));
    if (typeof args.temperature === 'number') completion.temperature = args.temperature;
  }
  if (EFFORT) completion.reasoning_effort = EFFORT;
  return {
    model: MODEL,
    inputs,
    ...(typeof instructions === 'string' ? {instructions} : {}),
    stream: stream === true,
    store: false,
    tools: [{type: 'web_search'}],
    completion_args: completion,
  };
}

/** Endpoint (below PREFIX) -> the service it belongs to, the path at Mistral and the rule for the body. */
const ROUTES = {
  'POST /v1/conversations': {service: 'web_search', path: '/v1/conversations', body: conversationRequest},
};

function send(res, status, body) {
  const text = JSON.stringify(body);
  res.writeHead(status, {'Content-Type': 'application/json', 'Content-Length': Buffer.byteLength(text)});
  res.end(text);
}

/** An error in the shape of Mistral's API, so the SDK in the browser reads it like one of Mistral. */
function refuse(res, status, message) {
  send(res, status, {object: 'error', message, type: 'mistral_services_error', code: status});
}

function authorized(req) {
  if (!GATEWAY_KEY) return false;
  const digest = (value) => createHash('sha256').update(value).digest();
  return timingSafeEqual(digest(req.headers.authorization ?? ''), digest(`Bearer ${GATEWAY_KEY}`));
}

async function readJson(req) {
  const chunks = [];
  let size = 0;
  for await (const chunk of req) {
    size += chunk.length;
    if (size > MAX_BODY) throw new Refusal(413, 'request too large');
    chunks.push(chunk);
  }
  try {
    return JSON.parse(Buffer.concat(chunks).toString('utf8'));
  } catch {
    throw new Refusal(400, 'request body must be JSON');
  }
}

async function forward(req, res, route) {
  const body = route.body(await readJson(req));
  // The browser gave up (closed dialog, "Abbrechen"): stop the request at Mistral too.
  const abort = new AbortController();
  res.on('close', () => {
    if (!res.writableFinished) abort.abort();
  });
  let upstream;
  try {
    upstream = await fetch(`${UPSTREAM}${route.path}`, {
      method: 'POST',
      headers: {
        Authorization: `Bearer ${MISTRAL_KEY}`,
        'Content-Type': 'application/json',
        Accept: body.stream ? 'text/event-stream' : 'application/json',
      },
      body: JSON.stringify(body),
      signal: abort.signal,
    });
  } catch (err) {
    if (abort.signal.aborted) return;
    throw new Refusal(502, `Mistral is not reachable: ${err?.cause?.code ?? err?.message ?? err}`);
  }
  res.writeHead(upstream.status, {
    'Content-Type': upstream.headers.get('content-type') ?? 'application/json',
    'Cache-Control': 'no-cache',
    // Reverse proxies in front must hand events on as they arrive.
    'X-Accel-Buffering': 'no',
  });
  try {
    for await (const chunk of upstream.body ?? []) res.write(chunk);
  } catch {
    // Cut by either side; whatever arrived was handed on.
  }
  res.end();
}

async function handle(req, res) {
  const path = (req.url ?? '').split('?')[0];
  if (req.method === 'GET' && path === '/healthz') return send(res, 200, {status: 'ok'});
  if (!path.startsWith(`${PREFIX}/`)) return refuse(res, 404, 'not found');
  if (!authorized(req)) return refuse(res, 401, 'unauthorized');
  const endpoint = `${req.method} ${path.slice(PREFIX.length)}`;
  // What is offered: the editor asks once and shows only that.
  if (endpoint === 'GET /v1/services') return send(res, 200, {services, model: MODEL});
  const route = ROUTES[endpoint];
  if (!route) return refuse(res, 404, 'not found');
  if (!services.includes(route.service)) return refuse(res, 404, `${route.service} is not offered`);
  await forward(req, res, route);
}

const server = createServer((req, res) => {
  const started = Date.now();
  res.on('close', () => {
    if (req.url !== '/healthz') {
      console.log(`${req.method} ${(req.url ?? '').split('?')[0]} ${res.statusCode} ${Date.now() - started}ms`);
    }
  });
  handle(req, res).catch((err) => {
    const status = err instanceof Refusal ? err.status : 500;
    if (!(err instanceof Refusal)) console.error(`error: ${err?.message ?? err}`);
    if (res.headersSent) res.end();
    else refuse(res, status, err instanceof Refusal ? err.message : 'internal error');
  });
});

server.listen(PORT, () => {
  if (!GATEWAY_KEY) console.error('mistral-services: LLM_GATEWAY_KEY is not set in .env; every request is refused.');
  const offered = services.length ? `offering ${services.join(', ')} with ${MODEL}` : 'offering nothing';
  const reason = !MISTRAL_KEY ? ' (LLM_MISTRAL_API_KEY is not set)' : !WEB_SEARCH ? ' (LLM_MISTRAL_WEB_SEARCH is off)' : '';
  console.log(`mistral-services: ${offered}${services.length ? '' : reason}, listening on ${PORT}`);
});

// Stop at once: open answers are streams that would keep the server alive.
for (const signal of ['SIGTERM', 'SIGINT']) {
  process.on(signal, () => {
    server.close(() => process.exit(0));
    server.closeAllConnections();
  });
}
