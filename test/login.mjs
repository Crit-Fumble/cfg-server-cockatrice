// Signs in to a running Servatrice over WebSocket the way a Cockatrice client does,
// and prints the server's answer to Command_Login.
//
//   node test/login.mjs <ws-url> <name> <password> <expected response code> [plain|web|desktop]
//   node test/login.mjs ws://127.0.0.1:4748/servatrice alice a-long-password RespOk web
//
// How the password goes over the wire:
//   plain    the password itself, in Command_Login.password.
//   web      Webatrice's way: ask for the salt, send the legacy hash (the salt, then base64 of
//            SHA-512 applied 1000 times to salt+password) in hashed_password.
//   desktop  the desktop client's way: ask for the salt and a nonce, answer the challenge
//            (HMAC-SHA256 under the legacy hash, or under the scrypt verifier once the account
//            has one), and after signing in to a legacy account, upgrade it to scrypt.
//
// A seat that signs in then enters the server's one room, where games are made and joined, and
// must be let in. Exits 0 when the answer is the expected code (RespOk, RespWrongPassword, ...)
// and a seat that signed in entered the room, 1 otherwise. Needs Node 22 (global WebSocket) and
// protobufjs. The protocol's .proto files are fetched from upstream at the commit the Dockerfile
// pins, so the test speaks the same protocol version as the image.

import { createHash, createHmac, randomBytes, scryptSync } from 'node:crypto'
import { mkdtemp, readFile, writeFile } from 'node:fs/promises'
import { tmpdir } from 'node:os'
import { join } from 'node:path'
import protobuf from 'protobufjs'

const [url, name, password, expected, mode = 'plain'] = process.argv.slice(2)
if (!url || !name || !password || !expected || !['plain', 'web', 'desktop'].includes(mode)) {
  console.error('usage: node test/login.mjs <ws-url> <name> <password> <expected response code> [plain|web|desktop]')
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

const SALT = 1
const LOGIN = 2
const JOIN_ROOM = 3
const SUBMIT_VERIFIER = 4
const ROOM_ID = 0
const SCRYPT = { N: 32768, r: 8, p: 1, maxmem: 64 * 1024 * 1024 }

/** libcockatrice_utility passwordhasher.cpp, computeHash. */
function legacyHash(salt) {
  let bytes = Buffer.from(salt + password, 'utf8')
  for (let i = 0; i < 1000; i++) bytes = createHash('sha512').update(bytes).digest()
  return salt + bytes.toString('base64')
}

const ws = new WebSocket(url)
ws.binaryType = 'arraybuffer'
const timer = setTimeout(() => finish('no answer within 30 s'), 30_000)
let upgradeAfterLogin = false

function finish(error) {
  clearTimeout(timer)
  ws.close()
  if (error) console.error(`FAIL: ${name}: ${error}`)
  process.exit(error ? 1 : 0)
}

function send(cmdId, command) {
  ws.send(CommandContainer.encode(CommandContainer.fromObject({ cmd_id: cmdId, session_command: [command] })).finish())
}

function login(credential) {
  send(LOGIN, { '.Command_Login.ext': { user_name: name, ...credential, clientver: `cfg-server-cockatrice test (${mode})` } })
}

/** The answer to the salt request: the credential this mode sends, or a code that ends the run. */
function onSalt(code, salt) {
  if (code !== 'RespOk') return code === expected ? finish(null) : finish(`asking for the salt: ${code}, expected ${expected}`)
  if (mode === 'web') return login({ hashed_password: legacyHash(salt.password_salt) })
  const nonce = Buffer.from(salt.nonce ?? [])
  if (nonce.length === 0) return finish('the server offered no challenge')
  const key = salt.needs_migration
    ? Buffer.from(legacyHash(salt.password_salt), 'utf8')
    : scryptSync(password, Buffer.from(salt.scrypt_salt, 'base64'), 64, SCRYPT)
  upgradeAfterLogin = !!salt.needs_migration
  const answer = createHmac('sha256', key).update(nonce).digest()
  login({ hashed_password: `$challenge$${nonce.toString('base64')}$${answer.toString('base64')}` })
}

function onLogin(code) {
  if (code !== expected) return finish(`expected ${expected}`)
  if (code !== 'RespOk') return finish(null)
  if (!upgradeAfterLogin) return send(JOIN_ROOM, { '.Command_JoinRoom.ext': { room_id: ROOM_ID } })
  const salt = randomBytes(16)
  const key = scryptSync(password, salt, 64, SCRYPT)
  const verifier = `$scrypt$${SCRYPT.N}$${SCRYPT.r}$${SCRYPT.p}$${salt.toString('base64')}$${key.toString('base64')}`
  send(SUBMIT_VERIFIER, { '.Command_SubmitPasswordVerifier.ext': { password_verifier: verifier } })
}

ws.onerror = (e) => finish(`websocket error: ${e.message ?? e.type}`)
ws.onmessage = (event) => {
  const msg = ServerMessage.toObject(ServerMessage.decode(new Uint8Array(event.data)), { enums: Number, bytes: Array })
  if (msg.session_event?.['.Event_ServerIdentification.ext']) {
    if (mode === 'plain') return login({ password })
    return send(SALT, { '.Command_RequestPasswordSalt.ext': { user_name: name } })
  }
  const cmdId = Number(msg.response?.cmd_id)
  if (![SALT, LOGIN, SUBMIT_VERIFIER, JOIN_ROOM].includes(cmdId)) return
  const code = ResponseCode.valuesById[msg.response.response_code] ?? String(msg.response.response_code)
  const step = { [SALT]: 'the salt', [LOGIN]: 'sign-in', [SUBMIT_VERIFIER]: 'the upgrade to scrypt', [JOIN_ROOM]: 'the room' }[cmdId]
  console.log(`${name} (${mode}): ${step}: ${code}`)
  if (cmdId === SALT) return onSalt(code, msg.response['.Response_PasswordSalt.ext'] ?? {})
  if (cmdId === LOGIN) return onLogin(code)
  if (cmdId === SUBMIT_VERIFIER) {
    if (code !== 'RespOk') return finish('signed in, but the server refused the scrypt verifier')
    return send(JOIN_ROOM, { '.Command_JoinRoom.ext': { room_id: ROOM_ID } })
  }
  return finish(code === 'RespOk' ? null : 'signed in, but may not enter the room')
}
