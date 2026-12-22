// Stand-in for Immich in the smoke test: two made-up photos, one without a location.
// Knows only the calls that Dawarich makes, and records every request that arrives.
import http from "node:http";

const { KEY, DAY } = process.env;
const photo = (n, exifInfo) => ({
  id: `00000000-0000-4000-8000-00000000000${n}`, type: "IMAGE", originalFileName: `made-up-${n}.jpg`,
  fileCreatedAt: `${DAY}T18:32:00.000Z`, localDateTime: `${DAY}T18:32:00.000Z`, visibility: "timeline", exifInfo,
});
const photos = [photo(1, { latitude: null, longitude: null }), photo(2, { latitude: 43.7311, longitude: 7.4199 })];
const calls = [];

http.createServer(async (req, res) => {
  let body = "";
  for await (const chunk of req) body += chunk;
  const send = (code, data) => { res.writeHead(code, { "content-type": "application/json" }); res.end(JSON.stringify(data)); };
  if (req.url === "/calls") return send(200, { calls, photos });
  calls.push(`${req.method} ${req.url}`);
  if (req.headers["x-api-key"] !== KEY) return send(401, { message: "Invalid API key" });
  const json = body ? JSON.parse(body) : {};
  if (req.url === "/api/search/metadata") return send(200, { assets: { items: json.page > 1 ? [] : photos.slice(0, json.size) } });
  const [, id, rest] = req.url.match(/^\/api\/assets\/([^/?]+)(.*)$/) ?? [];
  const found = photos.find((p) => p.id === id);
  if (!found) return send(404, {});
  if (rest === "/thumbnail?size=preview") return send(200, {});
  if (req.method === "PUT") { found.sent = Object.keys(json).sort().join(); Object.assign(found.exifInfo, json); }
  return send(200, found);
}).listen(2283);
