// OpenID Connect adapter between the OpenTalk controller and the built-in identity provider of
// OpenCloud (opentalk/builtin-idp.yml).
//
// The controller checks access tokens by token introspection (RFC 7662), which the built-in IDP
// does not offer. The adapter serves the discovery document of the IDP with itself as issuer and an
// added introspection endpoint. It answers introspection requests by asking the userinfo endpoint
// of the IDP, so the IDP itself decides whether a token is valid. Everything else (signing keys,
// userinfo) the controller gets directly from the IDP, at IDP_INTERNAL_URL if that is set: the
// container network then carries all requests, and the public domain need not resolve inside it.
//
// Internal only: the controller reaches it on the container network, and it answers introspection
// requests only with the client id and secret of the controller.
import http from 'node:http'
import { timingSafeEqual } from 'node:crypto'

const env = (name) => {
  const value = process.env[name]
  if (!value) throw new Error(`${name} is not set`)
  return value.replace(/\/+$/, '')
}
const IDP_URL = env('IDP_URL')
const IDP_INTERNAL_URL = process.env.IDP_INTERNAL_URL ? env('IDP_INTERNAL_URL') : IDP_URL
const ISSUER = env('ISSUER')
const CLIENT_ID = env('CLIENT_ID')
const CLIENT_SECRET = env('CLIENT_SECRET')
const PORT = Number(process.env.PORT || 8080)
const PATH = new URL(ISSUER).pathname.replace(/\/+$/, '')
const DISCOVERY_TTL_MS = 5 * 60 * 1000

let discovery = { document: undefined, fetched: 0 }

/** an endpoint of the IDP, at the address the containers reach it by */
const internal = (url) => (url?.startsWith(`${IDP_URL}/`) ? IDP_INTERNAL_URL + url.slice(IDP_URL.length) : url)

async function idpDiscovery() {
  if (discovery.document && Date.now() - discovery.fetched < DISCOVERY_TTL_MS) return discovery.document
  const response = await fetch(`${IDP_INTERNAL_URL}/.well-known/openid-configuration`)
  if (!response.ok) throw new Error(`discovery of ${IDP_URL} failed with HTTP ${response.status}`)
  discovery = { document: await response.json(), fetched: Date.now() }
  return discovery.document
}

function send(res, status, body, headers = {}) {
  res.writeHead(status, { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', ...headers })
  res.end(JSON.stringify(body))
}

function readBody(req, limit = 64 * 1024) {
  return new Promise((resolve, reject) => {
    let body = ''
    req.setEncoding('utf8')
    req.on('data', (chunk) => {
      body += chunk
      if (body.length > limit) reject(new Error('request body too large'))
    })
    req.on('end', () => resolve(body))
    req.on('error', reject)
  })
}

function equals(a, b) {
  const left = Buffer.from(String(a))
  const right = Buffer.from(String(b))
  return left.length === right.length && timingSafeEqual(left, right)
}

/** client_secret_basic or client_secret_post, as the token introspection spec allows */
function clientAuthenticated(req, form) {
  const [scheme, credentials] = (req.headers.authorization || '').split(' ')
  if (scheme?.toLowerCase() === 'basic' && credentials) {
    const decoded = Buffer.from(credentials, 'base64').toString()
    const separator = decoded.indexOf(':')
    const id = decodeURIComponent(decoded.slice(0, separator).replace(/\+/g, ' '))
    const secret = decodeURIComponent(decoded.slice(separator + 1).replace(/\+/g, ' '))
    return equals(id, CLIENT_ID) && equals(secret, CLIENT_SECRET)
  }
  return equals(form.get('client_id') || '', CLIENT_ID) && equals(form.get('client_secret') || '', CLIENT_SECRET)
}

/** The claims of a JWT, without checking it: the IDP has checked it already. */
function jwtClaims(token) {
  try {
    return JSON.parse(Buffer.from(token.split('.')[1], 'base64url').toString())
  } catch {
    return {}
  }
}

async function introspect(req, res) {
  const form = new URLSearchParams(await readBody(req))
  if (!clientAuthenticated(req, form)) {
    return send(res, 401, { error: 'invalid_client' }, { 'WWW-Authenticate': 'Basic realm="introspection"' })
  }
  const token = form.get('token')
  if (!token) return send(res, 400, { error: 'invalid_request' })

  const { userinfo_endpoint: userinfoEndpoint } = await idpDiscovery()
  const response = await fetch(internal(userinfoEndpoint), { headers: { Authorization: `Bearer ${token}` } })
  if (!response.ok) return send(res, 200, { active: false })
  const userinfo = await response.json()
  const claims = jwtClaims(token)
  if (!userinfo.sub || (claims.sub && claims.sub !== userinfo.sub)) return send(res, 200, { active: false })

  const audience = [].concat(claims.aud ?? [])
  send(res, 200, {
    active: true,
    sub: userinfo.sub,
    ...(userinfo.preferred_username && { username: userinfo.preferred_username }),
    ...(typeof claims.exp === 'number' && { exp: claims.exp }),
    ...(typeof claims.iat === 'number' && { iat: claims.iat }),
    ...(claims.iss && { iss: claims.iss }),
    ...(audience.length && { aud: audience, client_id: audience[0] }),
    ...(claims.scp && { scope: claims.scp })
  })
}

async function openidConfiguration(res) {
  const document = await idpDiscovery()
  send(res, 200, {
    ...document,
    issuer: ISSUER,
    jwks_uri: internal(document.jwks_uri),
    userinfo_endpoint: internal(document.userinfo_endpoint),
    introspection_endpoint: `${ISSUER}/introspect`,
    introspection_endpoint_auth_methods_supported: ['client_secret_basic', 'client_secret_post']
  })
}

const server = http.createServer(async (req, res) => {
  const path = new URL(req.url, 'http://adapter').pathname
  try {
    if (req.method === 'GET' && path === `${PATH}/.well-known/openid-configuration`) return await openidConfiguration(res)
    if (req.method === 'POST' && path === `${PATH}/introspect`) return await introspect(req, res)
    // healthy once the IDP answers, so the controller finds it when it starts
    if (req.method === 'GET' && path === '/healthz') return send(res, 200, { issuer: (await idpDiscovery()).issuer })
    send(res, 404, { error: 'not_found' })
  } catch (error) {
    console.error(`[opentalk-oidc-adapter] ${req.method} ${path}: ${error.message}`)
    send(res, 502, { error: 'server_error' })
  }
})

server.listen(PORT, () => console.log(`[opentalk-oidc-adapter] ${ISSUER} -> ${IDP_URL}, port ${PORT}`))
for (const signal of ['SIGTERM', 'SIGINT']) process.on(signal, () => server.close(() => process.exit(0)))
