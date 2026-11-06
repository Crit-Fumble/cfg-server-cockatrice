// Signs in to a running Servatrice over WebSocket the way the Cockatrice client
// does, and prints the server's answer to Command_Login.
//
//   node test/login.mjs <ws-url> <name> <password> <expected response code>
//   node test/login.mjs ws://127.0.0.1:4748/servatrice alice a-long-password RespOk
//
// Exits 0 when the answer is the expected code (RespOk, RespWrongPassword, ...),
// 1 otherwise. Needs Node 22 (global WebSocket) and protobufjs. The protocol's
// .proto files are fetched from upstream at the commit the Dockerfile pins, so
// the test speaks the same protocol version as the image.

import { mkdtemp, readFile, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import protobuf from 'protobufjs'

const [url, name, password, expected] = process.argv.slice(2)
if (!url || !name || !password || !expected) {
  console.error('usage: node test/login.mjs <ws-url> <name> <password> <expected response code>')
  process.exit(2)
}

const dockerfile = await readFile(new URL('../Dockerfile', import.meta.url), 'utf8')
const commit = dockerfile.match(/^ARG SERVATRICE_COMMIT=([0-9a-f]{40})$/m)?.[1]
if (!commit) throw new Error('no ARG SERVATRICE_COMMIT in the Dockerfile')

const PB = 'libcockatrice_protocol/libcockatrice/protocol/pb'
const headers = process.env.GITHUB_TOKEN ? { authorization: `Bearer ${process.env.GITHUB_TOKEN}` } : {}
const listing = await fetch(`https://api.github.com/repos/Cockatrice/Cockatrice/contents/${PB}?ref=${commit}`, { headers })
if (!listing.ok) throw new Error(`listing the .proto files: HTTP ${listing.status}`)
const files = (await listing.json()).map((f) => f.name).filter((n) => n.endsWith('.proto'))
const dir = await mkdtemp(join(tmpdir(), 'servatrice-pb-'))
for (let i = 0; i < files.length; i += 16) {
  await Promise.all(files.slice(i, i + 16).map(async (f) => {
    const res = await fetch(`https://raw.githubusercontent.com/Cockatrice/Cockatrice/${commit}/${PB}/${f}`)
    if (!res.ok) throw new Error(`${f}: HTTP ${res.status}`)
    await writeFile(join(dir, f), await res.text())
  }))
}

const root = new protobuf.Root()
root.resolvePath = (_origin, target) => join(dir, target.split('/').pop())
await root.load(files, { keepCase: true })
root.resolveAll()
const CommandContainer = root.lookupType('CommandContainer')
const ServerMessage = root.lookupType('ServerMessage')
const ResponseCode = root.lookupEnum('Response.ResponseCode')

const ws = new WebSocket(url)
ws.binaryType = 'arraybuffer'
const timer = setTimeout(() => finish('no answer within 15 s'), 15_000)

function finish(error, code) {
  clearTimeout(timer)
  ws.close()
  if (error) {
    console.error(`FAIL: ${error}`)
    process.exit(1)
  }
  const got = ResponseCode.valuesById[code] ?? String(code)
  console.log(`${name}: ${got}`)
  process.exit(got === expected ? 0 : 1)
}

ws.onerror = (e) => finish(`websocket error: ${e.message ?? e.type}`)
ws.onmessage = (event) => {
  const msg = ServerMessage.toObject(ServerMessage.decode(new Uint8Array(event.data)), { enums: Number })
  const ident = msg.session_event?.['.Event_ServerIdentification.ext']
  if (ident) {
    const login = CommandContainer.fromObject({
      cmd_id: 1,
      session_command: [{
        '.Command_Login.ext': { user_name: name, password, clientver: 'cfg-server-cockatrice test' },
      }],
    })
    ws.send(CommandContainer.encode(login).finish())
    return
  }
  if (msg.response?.cmd_id != null && Number(msg.response.cmd_id) === 1) finish(null, msg.response.response_code)
}
