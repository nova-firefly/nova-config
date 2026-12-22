// Test only: a stand-in for Authelia's OpenID Connect side. Signs everyone in without asking.
// The `who` cookie picks the group: "admins" (default) or anything else.
import http from "node:http"
import crypto from "node:crypto"

const issuer = process.env.ISSUER, port = Number(process.env.PORT ?? 9091)
const { publicKey, privateKey } = crypto.generateKeyPairSync("rsa", { modulusLength: 2048 })
const b64 = (v) => Buffer.from(typeof v === "string" ? v : JSON.stringify(v)).toString("base64url")
const jwt = (claims) => {
  const data = `${b64({ alg: "RS256", kid: "test", typ: "JWT" })}.${b64(claims)}`
  return `${data}.${crypto.sign("sha256", Buffer.from(data), privateKey).toString("base64url")}`
}
const codes = new Map()
const profile = (who) => ({ sub: `user-${who}`, name: "Made Up", email: `${who}@example.com`, groups: [who] })

http.createServer(async (req, res) => {
  const url = new URL(req.url, issuer)
  const json = (body) => { res.setHeader("content-type", "application/json"); res.end(JSON.stringify(body)) }
  switch (url.pathname) {
    case "/.well-known/openid-configuration":
      return json({
        issuer, authorization_endpoint: `${issuer}/authorize`, token_endpoint: `${issuer}/token`,
        jwks_uri: `${issuer}/jwks`, userinfo_endpoint: `${issuer}/userinfo`,
        response_types_supported: ["code"], subject_types_supported: ["public"],
        id_token_signing_alg_values_supported: ["RS256"], code_challenge_methods_supported: ["S256"],
        scopes_supported: ["openid", "profile", "email", "groups", "offline_access"],
      })
    case "/jwks":
      return json({ keys: [{ ...publicKey.export({ format: "jwk" }), kid: "test", alg: "RS256", use: "sig" }] })
    case "/authorize": {
      const code = crypto.randomUUID()
      codes.set(code, {
        nonce: url.searchParams.get("nonce"), aud: url.searchParams.get("client_id"),
        who: /who=([a-z]+)/.exec(req.headers.cookie ?? "")?.[1] ?? "admins",
      })
      const to = new URL(url.searchParams.get("redirect_uri"))
      to.searchParams.set("code", code)
      to.searchParams.set("state", url.searchParams.get("state") ?? "")
      res.writeHead(302, { location: to.href })
      return res.end()
    }
    case "/token": {
      let body = ""
      for await (const chunk of req) body += chunk
      const grant = codes.get(new URLSearchParams(body).get("code"))
      if (!grant) { res.statusCode = 400; return json({ error: "invalid_grant" }) }
      const now = Math.floor(Date.now() / 1000)
      return json({
        access_token: `at-${grant.who}`, refresh_token: crypto.randomUUID(), token_type: "Bearer", expires_in: 7200,
        id_token: jwt({ iss: issuer, aud: grant.aud, nonce: grant.nonce, iat: now, exp: now + 7200, ...profile(grant.who) }),
      })
    }
    case "/userinfo":
      return json(profile((req.headers.authorization ?? "").replace("Bearer at-", "")))
    default:
      res.statusCode = 404
      return res.end()
  }
}).listen(port, () => console.log("mock sign-in ready"))
