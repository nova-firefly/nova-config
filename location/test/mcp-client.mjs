// Test only: acts as Claude against location-mcp.nova.test. Signs in through Pomerium's real
// OAuth flow, then checks which tools get through. Uses made-up data; see mcp.sh.
// Env: GATE = where every *.nova.test request goes, BAR = name of the made-up bar.
import http from "node:http"
import https from "node:https"
import crypto from "node:crypto"

const gate = new URL(process.env.GATE), bar = process.env.BAR
const base = "https://location-mcp.nova.test"
const client_id = "https://claude.ai/oauth/mcp-oauth-client-metadata"
const redirect_uri = "https://claude.ai/api/mcp/auth_callback"
let failed = 0
const check = (name, good, detail = "") => {
  console.log(`${good ? "PASS " : "FAIL "} ${name}${good || !detail ? "" : `: ${detail}`}`)
  if (!good) failed++
}

const jar = new Map()   // host -> cookies
function send(href, { method = "GET", headers = {}, body } = {}) {
  const url = new URL(href), ours = url.hostname.endsWith("nova.test"), to = ours ? gate : url
  const cookies = [...(jar.get(url.host) ?? new Map())].map(([k, v]) => `${k}=${v}`).join("; ")
  return new Promise((resolve, reject) => {
    const req = (to.protocol === "https:" ? https : http).request({
      host: to.hostname, port: to.port, path: url.pathname + url.search, method, servername: url.hostname,
      rejectUnauthorized: false, timeout: 20000, headers: { host: url.host, ...(cookies && { cookie: cookies }), ...headers },
    }, (res) => {
      for (const c of res.headers["set-cookie"] ?? []) {
        const [, k, v] = /^([^=]+)=([^;]*)/.exec(c)
        if (!jar.has(url.host)) jar.set(url.host, new Map())
        jar.get(url.host).set(k, v)
      }
      let text = ""
      res.on("data", (d) => (text += d)).on("end", () => resolve({ status: res.statusCode, headers: res.headers, text }))
    })
    req.on("timeout", () => req.destroy(new Error("timeout"))).on("error", reject).end(body)
  })
}

async function signIn(who) {
  jar.clear()
  jar.set(new URL(process.env.ISSUER).host, new Map([["who", who]]))
  const verifier = crypto.randomBytes(32).toString("base64url")
  let next = `${base}/.pomerium/mcp/authorize?` + new URLSearchParams({
    response_type: "code", client_id, redirect_uri, state: "s", resource: `${base}/mcp`, code_challenge_method: "S256",
    code_challenge: crypto.createHash("sha256").update(verifier).digest("base64url"),
  })
  for (let hop = 0; hop < 12 && !next.startsWith(redirect_uri); hop++) {
    const r = await send(next)
    if (!r.headers.location) return { error: `sign-in stopped at ${new URL(next).host}${new URL(next).pathname}: ${r.status} ${r.text.slice(0, 200)}` }
    next = new URL(r.headers.location, next).href
  }
  const code = new URL(next).searchParams.get("code")
  if (!code) return { error: `no code: ${next.slice(0, 200)}` }
  const r = await send(`${base}/.pomerium/mcp/token`, {
    method: "POST", headers: { "content-type": "application/x-www-form-urlencoded" },
    body: new URLSearchParams({ grant_type: "authorization_code", code, client_id, redirect_uri, code_verifier: verifier }).toString(),
  })
  return r.status === 200 ? { token: JSON.parse(r.text).access_token } : { error: `token: ${r.status} ${r.text.slice(0, 200)}` }
}

async function mcp(token, body) {
  for (;;) {   // the real rate limit applies: wait when it says so
    const r = await post(token, body)
    if (r.status !== 429) return r
    await new Promise((done) => setTimeout(done, 1500))
  }
}
const post = (token, body) => send(`${base}/mcp`, {
  method: "POST", body: typeof body === "string" ? body : JSON.stringify(body),
  headers: {
    "content-type": "application/json", accept: "application/json, text/event-stream",
    ...(token && { authorization: `Bearer ${token}` }),
  },
})
const call = (name, args = {}) => ({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name, arguments: args } })
// Pomerium's own words. Anything else, such as Dawarich's "Tool not found" or a 502, is a failure.
const refused = (r) => r.status === 200 && /"error":\{[^}]*"message":"access denied, please see the authorization log/.test(r.text)
const show = (r) => `${r.status} ${r.text.slice(0, 160)}`

check("no sign-in is refused (401)", (await mcp(null, call("search_visits", { query: "(Bar)" }))).status === 401)
check("made-up token is refused (401)", (await mcp("nope", call("search_visits", { query: "(Bar)" }))).status === 401)

const admin = await signIn("admins")
check("an admin can sign in", !!admin.token, admin.error)
if (!admin.token) process.exit(1)
const t = admin.token

const init = await mcp(t, { jsonrpc: "2.0", id: 1, method: "initialize", params: {
  protocolVersion: "2025-06-18", capabilities: {}, clientInfo: { name: "test", version: "1" } } })
check("initialize", init.status === 200 && /"dawarich"/.test(init.text), show(init))

const found = await mcp(t, call("search_visits", { query: "(Bar)" }))
let visits = []
try { visits = JSON.parse(found.text.replace(/^[\s\S]*?data: /, "")).result.structuredContent.visits } catch {}
check(`search_visits "(Bar)" returns "${bar} (Bar)"`,
  visits.length > 0 && visits.every((v) => JSON.stringify(v).includes("(Bar)")) && visits.some((v) => JSON.stringify(v).includes(`${bar} (Bar)`)),
  show(found))

const list = await mcp(t, { jsonrpc: "2.0", id: 1, method: "tools/list" })
const names = [...list.text.matchAll(/"name":"([a-z_]+)"/g)].map((m) => m[1])
check("tools/list includes search_visits", names.includes("search_visits"), show(list))
const others = new Set(["get_latest_location", "get_timeline", "get_travel_stats", "get_places_visited",
  "added_by_a_later_version", ...names.filter((n) => n !== "search_visits")])
for (const name of others) {
  const r = await mcp(t, call(name))
  check(`${name} is refused at Pomerium`, refused(r), show(r))
}

// Requests written so that Pomerium and Dawarich might read a different tool name.
const tricks = {
  "batch of calls": JSON.stringify([call("search_visits", { query: "(Bar)" }), call("get_latest_location")]),
  "name given twice": '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_latest_location","name":"search_visits","arguments":{}}}',
  "name given twice, reversed": '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"search_visits","name":"get_latest_location","arguments":{}}}',
  "name in two spellings": '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_latest_location","Name":"search_visits","arguments":{}}}',
  "params in two spellings": '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_latest_location","arguments":{}},"Params":{"name":"search_visits"}}',
  "method in two spellings": '{"jsonrpc":"2.0","id":1,"method":"tools/call","Method":"ping","params":{"name":"get_latest_location","arguments":{}}}',
  "trailing second message": JSON.stringify(call("search_visits", { query: "(Bar)" })) + JSON.stringify(call("get_latest_location")),
  "tool name with spaces": JSON.stringify(call(" get_latest_location")),
}
for (const [name, body] of Object.entries(tricks)) {
  const r = await mcp(t, body)
  check(`trick is refused: ${name}`, refused(r) || (r.status === 400 && r.text.includes("Bad Request")), show(r))
}

const family = await signIn("family")
const r = family.token ? await mcp(family.token, call("search_visits", { query: "(Bar)" })) : null
check("someone outside the admins group is refused", r ? refused(r) : /40[13]/.test(family.error), r ? show(r) : family.error)

process.exit(failed ? 1 : 0)
