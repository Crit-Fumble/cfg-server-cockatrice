// Reads Webatrice's page from a running server and checks it is the build this image makes:
// the client itself, listing only its own server, with its fonts served beside it, no analytics
// measurement id, the policy that limits it to this origin and Scryfall, and the licenses.
//
//   node test/page.mjs http://127.0.0.1:8080 ["<frame-ancestors sources>"]
//
// The second argument is the frame-ancestors the server was started with (COCKATRICE_FRAME_ANCESTORS);
// absent, the default 'self'.
//
// Exits 0 when every check holds, 1 at the first that does not. Needs Node 22 (global fetch).

const [origin, ancestors = "'self'"] = process.argv.slice(2)
if (!origin) {
  console.error('usage: node test/page.mjs <origin>')
  process.exit(2)
}

function check(ok, what) {
  if (!ok) {
    console.error(`FAIL: ${what}`)
    process.exit(1)
  }
  console.log(`ok: ${what}`)
}

async function get(path) {
  const res = await fetch(new URL(path, origin), { redirect: 'manual' })
  return { status: res.status, type: res.headers.get('content-type') ?? '', csp: res.headers.get('content-security-policy') ?? '', body: await res.text() }
}

const index = await get('/')
check(index.status === 200 && index.type.startsWith('text/html'), `/ answers the page (${index.status} ${index.type})`)
check(index.body.includes('<div id="root">'), 'the page is the app shell')
check(/connect-src 'self' https:\/\/api\.scryfall\.com;/.test(index.csp), 'the page may connect to its own origin and Scryfall only')
check(index.csp.includes(`frame-ancestors ${ancestors};`), `only ${ancestors} may frame the page`)

const route = await get('/server')
check(route.status === 200 && route.body === index.body, 'an app route draws from the same page')

const scripts = [...index.body.matchAll(/<script[^>]+src="(\/assets\/[^"]+\.js)"/g)].map((m) => m[1])
check(scripts.length > 0, 'the page loads its script from /assets')
const chunks = [...index.body.matchAll(/(?:src|href)="(\/assets\/[^"]+\.js)"/g)].map((m) => m[1])
const code = (await Promise.all(chunks.map((c) => get(c)))).map((r) => r.body).join('\n')
check(code.includes('/servatrice'), 'the app lists the server beside it, at /servatrice')
check(!/chickatrice|cockatrice\.us|tetrarch\.co/.test(code), 'the app lists no other server')
check(!code.includes('fonts.googleapis.com'), 'the app asks Google for no fonts')

const styles = [...index.body.matchAll(/<link[^>]+href="(\/assets\/[^"]+\.css)"/g)].map((m) => m[1])
check(styles.length > 0, 'the page loads its styles from /assets')
const css = (await Promise.all(styles.map((s) => get(s)))).map((r) => r.body).join('\n')
check(!/fonts\.(googleapis|gstatic)\.com/.test(css), 'the styles fetch no fonts from Google')
for (const family of ['Open Sans', 'Teko', 'Nunito']) {
  check(css.includes(`font-family:${family}`) || css.includes(`font-family:"${family}"`), `the styles declare ${family}`)
}
const font = css.match(/url\((\/assets\/[^)]+\.woff2)\)/)?.[1]
check(!!font, 'a font is served from /assets')
const fontRes = await fetch(new URL(font, origin))
check(fontRes.ok && (fontRes.headers.get('content-type') ?? '').startsWith('font/woff2'), `${font} is served as font/woff2`)

const env = await get('/env.js')
check(env.status === 200 && env.body.includes('RR_GA_KEY: ""'), 'env.js carries no analytics measurement id')

for (const license of ['webatrice-GPL-2.0', 'open-sans-OFL-1.1', 'teko-OFL-1.1', 'nunito-OFL-1.1']) {
  const res = await get(`/licenses/${license}.txt`)
  check(res.status === 200 && res.body.length > 1000, `/licenses/${license}.txt is served`)
}
