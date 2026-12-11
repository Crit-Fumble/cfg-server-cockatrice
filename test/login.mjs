// Signs in to a running Servatrice over WebSocket the way the Cockatrice client
// does, and prints the server's answer to Command_Login.
//
//   node test/login.mjs <ws-url> <name> <password> <expected response code>
//   node test/login.mjs ws://127.0.0.1:4748/servatrice alice a-long-password RespOk
//
// A seat that signs in then enters the server's one room, where games are made and
// joined, and must be let in. Exits 0 when the answer is the expected code (RespOk,
// RespWrongPassword, ...) and a seat that signed in entered the room, 1 otherwise.
// Needs Node 22 (global WebSocket) and protobufjs. The protocol's .proto files are
// fetched from upstream at the commit the Dockerfile pins, so the test speaks the
// same protocol version as the image.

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

const LOGIN = 1
const JOIN_ROOM = 2
const ROOM_ID = 0

const ws = new WebSocket(url)
ws.binaryType = 'arraybuffer'
const timer = setTimeout(() => finish('no answer within 15 s'), 15_000)

function finish(error) {
  clearTimeout(timer)
  ws.close()
  if (error) console.error(`FAIL: ${name}: ${error}`)
  process.exit(error ? 1 : 0)
}

function send(cmdId, command) {
  ws.send(CommandContainer.encode(CommandContainer.fromObject({ cmd_id: cmdId, session_command: [command] })).finish())
}

function onAnswer(cmdId, code) {
  const got = ResponseCode.valuesById[code] ?? String(code)
  console.log(`${name}: ${cmdId === LOGIN ? 'sign-in' : 'the room'}: ${got}`)
  if (cmdId === JOIN_ROOM) return finish(got === 'RespOk' ? null : 'signed in, but may not enter the room')
  if (got !== expected) return finish(`expected ${expected}`)
  if (got !== 'RespOk') return finish(null)
  send(JOIN_ROOM, { '.Command_JoinRoom.ext': { room_id: ROOM_ID } })
}

ws.onerror = (e) => finish(`websocket error: ${e.message ?? e.type}`)
ws.onmessage = (event) => {
  const msg = ServerMessage.toObject(ServerMessage.decode(new Uint8Array(event.data)), { enums: Number })
  const ident = msg.session_event?.['.Event_ServerIdentification.ext']
  if (ident) {
    send(LOGIN, { '.Command_Login.ext': { user_name: name, password, clientver: 'cfg-server-cockatrice test' } })
    return
  }
  const cmdId = Number(msg.response?.cmd_id)
  if (cmdId === LOGIN || cmdId === JOIN_ROOM) onAnswer(cmdId, msg.response.response_code)
}
