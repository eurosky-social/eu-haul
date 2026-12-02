// Local atproto network for exercising eu-haul migrations end to end.
//
// Starts, all in memory (state is gone when the process stops):
//   - a PLC directory                      http://localhost:2582
//   - the source PDS (handles *.test)      http://localhost:2583
//   - the target PDS (handles *.test2)     http://localhost:2584
//   - a fixtures/email info server         http://localhost:2589
// and seeds the source PDS with the FIXTURES accounts below.
//
// The PDSes advertise http://localhost:<port> in DID documents, so whatever
// talks to them must see these ports on localhost: see
// docker-compose.atproto-dev.yml and docs/ATPROTO_DEV_ENV.md.

import http from 'node:http'
import zlib from 'node:zlib'
import {
  TestPds,
  TestPlc,
  mockNetworkUtilities,
} from '@atproto/dev-env'

const PLC_PORT = Number(process.env.PLC_PORT ?? 2582)
const SOURCE_PDS_PORT = Number(process.env.SOURCE_PDS_PORT ?? 2583)
const TARGET_PDS_PORT = Number(process.env.TARGET_PDS_PORT ?? 2584)
const INFO_PORT = Number(process.env.INFO_PORT ?? 2589)

// Test values only. Each account is created on the source PDS; migrate it to
// the target PDS with a new handle such as <name>.test2.
const FIXTURES = [
  {
    // Everything eu-haul moves: profile with avatar, posts with images,
    // follows, preferences and spaces.
    name: 'alice',
    posts: 25,
    images: 5,
    follows: ['bob', 'carol'],
    preferences: true,
    spaces: [
      { spaceType: 'com.example.group', collection: 'com.example.groupPost', records: 5 },
      { spaceType: 'com.example.group', collection: 'com.example.groupNote', records: 3 },
    ],
  },
  // A small, plain account: a few posts, no blobs, no spaces.
  { name: 'bob', posts: 3, images: 0, follows: ['alice'] },
  // Volume: many records and blobs, for progress and batching.
  { name: 'carol', posts: 500, images: 40, follows: ['alice', 'bob'] },
  // An account with nothing in it but the account itself.
  { name: 'dan', posts: 0, images: 0, profile: false },
]

const password = (name) => `${name}-pass`
const email = (name) => `${name}@test.com`

// --- network ---------------------------------------------------------------

const plc = await TestPlc.create({ port: PLC_PORT })

const source = await TestPds.create({
  port: SOURCE_PDS_PORT,
  hostname: 'localhost',
  // Distinct service DIDs: eu-haul treats PDSes with the same one as the
  // same server (GoatService.same_pds?).
  serviceDid: `did:web:localhost%3A${SOURCE_PDS_PORT}`,
  didPlcUrl: plc.url,
  serviceName: 'Source PDS (dev)',
  serviceHandleDomains: ['.test'],
})

const target = await TestPds.create({
  port: TARGET_PDS_PORT,
  hostname: 'localhost',
  // Distinct service DIDs: eu-haul treats PDSes with the same one as the
  // same server (GoatService.same_pds?).
  serviceDid: `did:web:localhost%3A${TARGET_PDS_PORT}`,
  didPlcUrl: plc.url,
  serviceName: 'Target PDS (dev)',
  serviceHandleDomains: ['.test2'],
})

// Lets each PDS resolve *.test / *.test2 handles against the other.
mockNetworkUtilities([source, target])

// --- email capture -----------------------------------------------------------
// The PDS mailer has no SMTP in dev; keep what it sends so the PLC token (and
// email confirmation codes) can be read back.

const emails = []
const TOKEN_RE = /\b[A-Z0-9]{5}-[A-Z0-9]{5}\b/

for (const [label, pds] of [['source', source], ['target', target]]) {
  const transporter = pds.ctx.mailer.transporter
  const sendMail = transporter.sendMail.bind(transporter)
  transporter.sendMail = async (opts) => {
    const result = await sendMail(opts)
    const text = typeof opts.text === 'string' ? opts.text : ''
    const html = typeof opts.html === 'string' ? opts.html : ''
    const token = (text.match(TOKEN_RE) ?? html.match(TOKEN_RE) ?? [])[0] ?? null
    const entry = {
      pds: label,
      to: String(opts.to),
      subject: opts.subject,
      token,
      sentAt: new Date().toISOString(),
    }
    emails.push(entry)
    console.log(`✉️  [${label}] to=${entry.to} subject="${entry.subject}" token=${token ?? '-'}`)
    return result
  }
}

// --- seeding -----------------------------------------------------------------

// A small solid-colour PNG; the colour makes each blob (and its CID) unique.
const png = (seed, size = 16) => {
  const chunk = (type, data) => {
    const len = Buffer.alloc(4)
    len.writeUInt32BE(data.length)
    const body = Buffer.concat([Buffer.from(type, 'ascii'), data])
    const crc = Buffer.alloc(4)
    crc.writeUInt32BE(zlib.crc32(body))
    return Buffer.concat([len, body, crc])
  }
  const ihdr = Buffer.alloc(13)
  ihdr.writeUInt32BE(size, 0)
  ihdr.writeUInt32BE(size, 4)
  ihdr[8] = 8 // bit depth
  ihdr[9] = 2 // truecolour RGB
  const rgb = [(seed * 67) % 256, (seed * 131) % 256, (seed * 199) % 256]
  const row = Buffer.concat([Buffer.from([0]), Buffer.from(Array(size).fill(rgb).flat())])
  const raw = Buffer.concat(Array(size).fill(row))
  return Buffer.concat([
    Buffer.from([0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
    chunk('IHDR', ihdr),
    chunk('IDAT', zlib.deflateSync(raw)),
    chunk('IEND', Buffer.alloc(0)),
  ])
}

let blobSeed = 1
const uploadImage = async (agent) => {
  const res = await agent.com.atproto.repo.uploadBlob(png(blobSeed++), {
    encoding: 'image/png',
  })
  return res.data.blob
}

const now = () => new Date().toISOString()

const applyCreates = async (agent, did, writes) => {
  for (let i = 0; i < writes.length; i += 100) {
    await agent.com.atproto.repo.applyWrites({
      repo: did,
      writes: writes.slice(i, i + 100).map((w) => ({
        $type: 'com.atproto.repo.applyWrites#create',
        ...w,
      })),
    })
  }
}

const xrpcPost = async (agent, nsid, body) => {
  const res = await fetch(`${source.url}/xrpc/${nsid}`, {
    method: 'POST',
    headers: {
      authorization: `Bearer ${agent.session.accessJwt}`,
      'content-type': 'application/json',
    },
    body: JSON.stringify(body),
  })
  const json = await res.json().catch(() => ({}))
  if (!res.ok) throw new Error(`${nsid}: ${res.status} ${JSON.stringify(json)}`)
  return json
}

const accounts = {}

for (const f of FIXTURES) {
  const agent = source.getAgent()
  const handle = `${f.name}.test`
  await agent.createAccount({ handle, email: email(f.name), password: password(f.name) })
  accounts[f.name] = {
    handle,
    did: agent.session.did,
    email: email(f.name),
    password: password(f.name),
    suggestedNewHandle: `${f.name}.test2`,
    agent,
    counts: { posts: 0, images: 0, follows: 0, spaces: 0, spaceRecords: 0 },
  }
}

for (const f of FIXTURES) {
  const acct = accounts[f.name]
  const { agent, did } = acct

  if (f.profile !== false) {
    const avatar = f.images > 0 ? await uploadImage(agent) : undefined
    await agent.com.atproto.repo.putRecord({
      repo: did,
      collection: 'app.bsky.actor.profile',
      rkey: 'self',
      record: {
        $type: 'app.bsky.actor.profile',
        displayName: f.name[0].toUpperCase() + f.name.slice(1),
        description: `eu-haul migration fixture (${f.posts} posts, ${f.images} images)`,
        ...(avatar ? { avatar } : {}),
      },
    })
  }

  // Images beyond the avatar go one per post, on the first posts.
  const imagePosts = Math.max(0, (f.images ?? 0) - 1)
  const posts = []
  for (let i = 0; i < f.posts; i++) {
    const record = {
      $type: 'app.bsky.feed.post',
      text: `${f.name} post #${i + 1}`,
      createdAt: now(),
    }
    if (i < imagePosts) {
      record.embed = {
        $type: 'app.bsky.embed.images',
        images: [{ image: await uploadImage(agent), alt: `image ${i + 1}` }],
      }
    }
    posts.push({ collection: 'app.bsky.feed.post', value: record })
  }
  await applyCreates(agent, did, posts)
  acct.counts.posts = posts.length
  acct.counts.images = f.images ?? 0

  const follows = (f.follows ?? []).map((name) => ({
    collection: 'app.bsky.graph.follow',
    value: { $type: 'app.bsky.graph.follow', subject: accounts[name].did, createdAt: now() },
  }))
  await applyCreates(agent, did, follows)
  acct.counts.follows = follows.length

  if (f.preferences) {
    await agent.app.bsky.actor.putPreferences({
      preferences: [
        { $type: 'app.bsky.actor.defs#adultContentPref', enabled: true },
        {
          $type: 'app.bsky.actor.defs#contentLabelPref',
          label: 'graphic-media',
          visibility: 'warn',
        },
      ],
    })
  }

  for (const s of f.spaces ?? []) {
    try {
      const { space } = await xrpcPost(agent, 'com.atproto.space.createSpace', {
        spaceType: s.spaceType,
        policy: { $type: 'com.atproto.personalspace.policy' },
      })
      for (let i = 0; i < s.records; i++) {
        await xrpcPost(agent, 'com.atproto.space.createRecord', {
          space,
          repo: did,
          collection: s.collection,
          record: { $type: s.collection, text: `${f.name} ${s.collection} #${i + 1}`, createdAt: now() },
        })
      }
      acct.counts.spaces += 1
      acct.counts.spaceRecords += s.records
    } catch (err) {
      console.warn(`⚠️  ${acct.handle}: could not seed space ${s.spaceType}: ${err.message}`)
    }
  }
}

await source.processAll()

// --- info server -------------------------------------------------------------

const manifest = {
  plc: plc.url,
  sourcePds: source.url,
  targetPds: target.url,
  accounts: Object.values(accounts).map(({ agent, ...rest }) => rest),
}

const send = (res, status, body) => {
  res.writeHead(status, { 'content-type': 'application/json' })
  res.end(JSON.stringify(body, null, 2))
}

http
  .createServer((req, res) => {
    const url = new URL(req.url, 'http://localhost')
    const to = url.searchParams.get('to')
    const matching = to ? emails.filter((e) => e.to.includes(to)) : emails
    if (url.pathname === '/' || url.pathname === '/fixtures') return send(res, 200, manifest)
    if (url.pathname === '/emails') return send(res, 200, matching)
    if (url.pathname === '/emails/latest') {
      const last = matching.at(-1)
      return last ? send(res, 200, last) : send(res, 404, { error: 'no email yet' })
    }
    send(res, 404, { error: 'not found' })
  })
  .listen(INFO_PORT)

console.log(`
👤 PLC          ${plc.url}
🌞 Source PDS   ${source.url}   (handles *.test)
🌞 Target PDS   ${target.url}   (handles *.test2)
📋 Fixtures     http://localhost:${INFO_PORT}/fixtures
✉️  Emails       http://localhost:${INFO_PORT}/emails/latest?to=<email>
`)
for (const a of manifest.accounts) {
  const c = a.counts
  console.log(
    `  ${a.handle.padEnd(11)} ${a.password.padEnd(11)} ${a.did}  ` +
      `posts=${c.posts} images=${c.images} follows=${c.follows} spaces=${c.spaces}/${c.spaceRecords} records`,
  )
}
console.log('\n✅ atproto dev network ready')

const shutdown = async () => {
  await Promise.allSettled([source.close(), target.close(), plc.close()])
  process.exit(0)
}
process.on('SIGINT', shutdown)
process.on('SIGTERM', shutdown)
