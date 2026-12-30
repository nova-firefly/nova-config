// Browser half of smoke.sh. Fails if a page tries to contact any other host.
import { chromium } from "playwright-core"

const [mode, day] = process.argv.slice(2)
const origin = "https://location.nova.test"
const login = { email: "test@example.com", password: "made-up-password-1" }
const browser = await chromium.launch({
  channel: "chrome",
  args: [`--host-resolver-rules=MAP location.nova.test ${process.env.PROXY_IP}`, "--enable-unsafe-swiftshader"],
})
const context = await browser.newContext({
  ignoreHTTPSErrors: true,
  httpCredentials: { username: "test", password: "test" },
  viewport: { width: 1200, height: 800 },
})
const page = await context.newPage()
process.on("uncaughtException", async (e) => {
  console.log("FAIL  browser:", e.message.split("\n")[0], "at", page.url())
  console.log(answered.slice(-12).join("\n"))
  await page.screenshot({ path: "/tmp/map.png" }).catch(() => {})
  process.exit(1)
})
const answered = [], blocked = []
page.on("response", (r) => answered.push(`${r.status()} ${r.url()}`))
page.on("console", (m) => { if (/Content Security Policy/i.test(m.text())) blocked.push(m.text().slice(0, 300)) })

if (mode === "setup") {
  await page.goto(`${origin}/setup/new`)
  await page.fill('[name="user[email]"]', login.email)
  await page.fill('[name="user[password]"]', login.password)
  await page.fill('[name="user[password_confirmation]"]', login.password)
  await page.locator('[name="user[password_confirmation]"]').press("Enter")
  await page.waitForURL((u) => !u.pathname.startsWith("/setup"), { timeout: 30000 })
  console.log("PASS  first admin created, landed on", new URL(page.url()).pathname)
} else {
  await page.goto(`${origin}/users/sign_in`)
  await page.fill('[name="user[email]"]', login.email)
  await page.fill('[name="user[password]"]', login.password)
  await page.locator('[name="user[password]"]').press("Enter")
  await page.waitForURL((u) => !u.pathname.includes("sign_in"), { timeout: 30000 })
  await page.goto(`${origin}/map/v2?start_at=${day}T00:00&end_at=${day}T23:59`)
  await page.waitForTimeout(20000)
  await page.screenshot({ path: "/tmp/map.png" })
}

const outside = answered.filter((a) => !a.split(" ")[1].startsWith(origin) && !/^\d+ (data|blob):/.test(a))
for (const b of new Set(blocked)) console.log("blocked by policy:", b)
if (outside.length) { console.log("FAIL  contacted other hosts:\n" + outside.join("\n")); process.exit(1) }
console.log("PASS  no other host contacted")
if (mode === "map") {
  const count = (re) => answered.filter((a) => re.test(a)).length
  const tiles = count(/^200 .*\/basemap\/\d+/), fonts = count(/^200 .*\/basemap-assets\/fonts/), icons = count(/^200 .*\/basemap-assets\/sprites/)
  console.log(`local tiles ${tiles}, fonts ${fonts}, icons ${icons}`)
  if (!tiles || !fonts || !icons) { console.log("FAIL  local map incomplete\n" + answered.filter((a) => /basemap|styles/.test(a)).join("\n")); process.exit(1) }
  console.log("PASS  map drawn from local tiles, fonts and icons")
  const chips = await page.locator(".tag-chip--toggle").evaluateAll((all) => all.map((c) => c.dataset.tagName))
  if (chips[0] !== "serves alcohol" || !chips.includes("restaurant")) { console.log("FAIL  timeline tags: " + chips.join(", ")); process.exit(1) }
  console.log("PASS  timeline offers Serves Alcohol first")
}
await browser.close()
