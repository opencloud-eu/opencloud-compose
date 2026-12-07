// Mistral services (ai/llm-gateway.yml): the door to Mistral's own API for the
// applications of this server, first of all the assistant of the typst-editor.
// Three services, each in Mistral's format:
//   chat        a request to the model            POST {prefix}/v1/chat/completions
//   ocr         text, tables and images of a PDF  POST {prefix}/v1/ocr
//               or scan (document service)
//   web_search  a request the model may research  POST {prefix}/v1/conversations
//               on the web for (conversations API)
// GET {prefix}/v1/services tells a client which of them are offered.
//
// The browser talks to it with Mistral's SDK; this service decides what passes:
//   - only the endpoints listed in ROUTES, everything else is 404
//   - the built-in tools and the reasoning effort come from the server's
//     configuration, never from the request; the request may pick a model
//     only from the server's list (MISTRAL_MODELS), anything else gets the
//     first model of that list
//   - nothing is stored at Mistral (conversations: store false)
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
// Reasoning effort of a model whose entry names none.
const EFFORT = env.MISTRAL_EFFORT ?? '';

/**
 * The chat models a request may pick, each with the reasoning effort set for
 * it: MISTRAL_MODELS, entries separated by commas or blanks, each
 * `id:effort` ("zai-glm-5-4:max"). Without `:effort` an entry gets
 * MISTRAL_EFFORT, with an empty one (`id:`) none. The first entry is the
 * default. Without the list, MISTRAL_MODEL is the only model.
 */
function parseModels(list) {
  const models = [];
  for (const entry of (list ?? '').split(/[\s,]+/).filter(Boolean)) {
    const colon = entry.indexOf(':');
    const id = colon < 0 ? entry : entry.slice(0, colon);
    const effort = colon < 0 ? EFFORT : entry.slice(colon + 1);
    if (id && !models.some((model) => model.id === id)) models.push({id, effort});
  }
  return models;
}

const listed = parseModels(env.MISTRAL_MODELS);
const MODELS = listed.length ? listed : [{id: env.MISTRAL_MODEL || 'mistral-large-latest', effort: EFFORT}];
const DEFAULT_MODEL = MODELS[0];
// The model that researches, when it is to be a fixed one; else the one the request picked.
const SEARCH_MODEL = env.MISTRAL_SEARCH_MODEL || '';
// Set to empty, the document service is switched off.
const OCR_MODEL = env.MISTRAL_OCR_MODEL ?? 'mistral-ocr-latest';
const WEB_SEARCH = !/^(|false|0|no|off)$/i.test((env.MISTRAL_WEB_SEARCH ?? 'true').trim());
// Limit for the tokens of an answer; 0 or unset: none (the model's own). The
// model's reasoning counts against it, so a low limit cuts answers off.
const MAX_TOKENS = Math.max(0, Math.floor(Number(env.MISTRAL_MAX_TOKENS || 0))) || 0;
// Limit for the bytes of a request (images and PDFs go along as Base64).
const MAX_BODY = Number(env.MAX_BODY_BYTES || 40 * 1024 * 1024);

/** What this service offers with the present configuration. */
const services = !MISTRAL_KEY ? [] : ['chat', ...(OCR_MODEL ? ['ocr'] : []), ...(WEB_SEARCH ? ['web_search'] : [])];

class Refusal extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

// The rules for the bodies: what the caller may choose is copied field by
// field, the rest is set here or left out.

function object(input) {
  if (!input || typeof input !== 'object' || Array.isArray(input)) throw new Refusal(400, 'request body must be a JSON object');
  return input;
}

function copy(input, fields) {
  return Object.fromEntries(fields.filter((field) => input[field] !== undefined && input[field] !== null).map((field) => [field, input[field]]));
}

/** The model a request names, when it is on the list; else the default. */
function pickModel(asked) {
  return MODELS.find((model) => model.id === asked) ?? DEFAULT_MODEL;
}

/** The limit for an answer: what the caller asks for, at most the server's; nothing when neither names one. */
function maxTokens(asked) {
  const wanted = Number.isFinite(asked) && asked >= 1 ? Math.floor(asked) : 0;
  const limit = wanted && MAX_TOKENS ? Math.min(wanted, MAX_TOKENS) : wanted || MAX_TOKENS;
  return limit ? {max_tokens: limit} : {};
}

/** Mistral's chat completions. Tools are those the caller runs itself; Mistral's built-in ones stay closed here. */
function chatRequest(input) {
  const {messages, stream, max_tokens: limit, tools} = object(input);
  if (!Array.isArray(messages) || !messages.length) throw new Refusal(400, 'messages must be a list');
  const functions = Array.isArray(tools) ? tools.filter((tool) => tool?.type === 'function') : [];
  const model = pickModel(input.model);
  return {
    model: model.id,
    messages,
    stream: stream === true,
    ...copy(input, ['temperature', 'top_p', 'stop', 'random_seed', 'response_format', 'presence_penalty', 'frequency_penalty']),
    ...maxTokens(limit),
    ...(functions.length ? {tools: functions, ...copy(input, ['tool_choice', 'parallel_tool_calls'])} : {}),
    ...(model.effort ? {reasoning_effort: model.effort} : {}),
  };
}

/** Mistral's document service. The document comes along as a URL (data URL of a file or image); stored files stay closed. */
function ocrRequest(input) {
  const {document} = object(input);
  if (!['document_url', 'image_url'].includes(document?.type)) throw new Refusal(400, 'document must be a document_url or an image_url');
  return {
    model: OCR_MODEL,
    document,
    ...copy(input, ['pages', 'include_image_base64', 'image_limit', 'image_min_size', 'table_format', 'extract_header', 'extract_footer']),
  };
}

/** Mistral's conversations API with its web search. */
function conversationRequest(input) {
  const {inputs, instructions, stream, completion_args: args} = object(input);
  if (typeof inputs !== 'string' && !Array.isArray(inputs)) throw new Refusal(400, 'inputs must be a string or a list');
  const given = args && typeof args === 'object' ? args : {};
  const completion = {...maxTokens(given.max_tokens)};
  if (typeof given.temperature === 'number') completion.temperature = given.temperature;
  // A fixed search model gets its effort from the list, or MISTRAL_EFFORT when it is not on it.
  const model = SEARCH_MODEL
    ? MODELS.find((entry) => entry.id === SEARCH_MODEL) ?? {id: SEARCH_MODEL, effort: EFFORT}
    : pickModel(input.model);
  if (model.effort) completion.reasoning_effort = model.effort;
  return {
    model: model.id,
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
  'POST /v1/chat/completions': {service: 'chat', path: '/v1/chat/completions', body: chatRequest},
  'POST /v1/ocr': {service: 'ocr', path: '/v1/ocr', body: ocrRequest},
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
  if (endpoint === 'GET /v1/services') {
    return send(res, 200, {
      services,
      model: DEFAULT_MODEL.id,
      models: MODELS,
      ...(SEARCH_MODEL ? {search_model: SEARCH_MODEL} : {}),
      ...(MAX_TOKENS ? {max_tokens: MAX_TOKENS} : {}),
    });
  }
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
  const models = MODELS.map((model) => (model.effort ? `${model.id} (${model.effort})` : model.id)).join(', ');
  const offered = services.length ? `offering ${services.join(', ')} with ${models}` : 'offering nothing (LLM_MISTRAL_API_KEY is not set)';
  console.log(`mistral-services: ${offered}, listening on ${PORT}`);
});

// Stop at once: open answers are streams that would keep the server alive.
for (const signal of ['SIGTERM', 'SIGINT']) {
  process.on(signal, () => {
    server.close(() => process.exit(0));
    server.closeAllConnections();
  });
}
