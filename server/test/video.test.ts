/**
 * 视频上传、Range 分段读取与 CSP media-src 校验测试。
 */
import assert from 'node:assert/strict'
import { after, before, beforeEach, describe, it } from 'node:test'
import { rm } from 'node:fs/promises'
import type { FastifyInstance } from 'fastify'
import { buildApp } from '../src/app.js'
import { config } from '../src/config.js'
import { migrate } from '../src/db/migrate.js'
import { pool } from '../src/db/pool.js'

let app: FastifyInstance
let token = ''
let familyId = ''

before(async () => {
  process.env.NODE_ENV = 'test'
  await migrate()
  app = await buildApp({ disableRateLimit: true, disableStatic: true })
  await app.ready()
})

after(async () => {
  await app.close()
  await pool.end()
  await rm(config.dataDir, { recursive: true, force: true }).catch(() => undefined)
})

beforeEach(async () => {
  await pool.query(
    `TRUNCATE push_tokens, homework_sessions, homework, children, families, sessions, app_releases CASCADE`,
  )
  const fam = await app.inject({
    method: 'POST',
    url: '/auth/v1/families',
    payload: { name: '视频测试家' },
  })
  assert.equal(fam.statusCode, 201)
  const b = fam.json() as { access_token: string; family: { id: string } }
  token = b.access_token
  familyId = b.family.id
})

describe('视频上传与播放能力', () => {
  it('/v1/storage/config 返回 max_video_bytes 且响应头 CSP 包含 media-src', async () => {
    const res = await app.inject({ method: 'GET', url: '/v1/storage/config' })
    assert.equal(res.statusCode, 200)
    const body = res.json() as { max_image_bytes: number; max_video_bytes: number }
    assert.equal(body.max_image_bytes, 20 * 1024 * 1024)
    assert.equal(body.max_video_bytes, 100 * 1024 * 1024)

    const csp = String(res.headers['content-security-policy'] ?? '')
    assert.ok(csp.includes("media-src 'self' data: blob:"), `CSP 缺少 media-src: ${csp}`)
  })

  it('支持 MP4 流式上传、正确 Content-Type 与 HTTP 206 Range 拖动播放', async () => {
    const fakeMp4 = Buffer.from('00000018ftypmp4200000000mp42isom_video_payload_bytes')
    const key = `f/${familyId}/homework/hw-v1/att-vid1.mp4`

    const up = await app.inject({
      method: 'POST',
      url: `/v1/storages/object/homework/${key}`,
      headers: {
        authorization: `Bearer ${token}`,
        'content-type': 'video/mp4',
      },
      payload: fakeMp4,
    })
    assert.equal(up.statusCode, 200)

    const getAll = await app.inject({
      method: 'GET',
      url: `/v1/storages/object/homework/${key}`,
    })
    assert.equal(getAll.statusCode, 200)
    assert.equal(getAll.headers['content-type'], 'video/mp4')
    assert.equal(getAll.headers['accept-ranges'], 'bytes')
    assert.deepEqual(getAll.rawPayload, fakeMp4)

    const partial = await app.inject({
      method: 'GET',
      url: `/v1/storages/object/homework/${key}`,
      headers: { range: 'bytes=0-15' },
    })
    assert.equal(partial.statusCode, 206)
    assert.equal(partial.headers['content-type'], 'video/mp4')
    assert.equal(partial.headers['content-range'], `bytes 0-15/${fakeMp4.length}`)
    assert.deepEqual(partial.rawPayload, fakeMp4.subarray(0, 16))
  })

  it('拒绝非法 MIME 且图片仍受 20MB 上限约束', async () => {
    const bad = await app.inject({
      method: 'POST',
      url: `/v1/storages/object/homework/f/${familyId}/homework/hw-v1/att-bad.exe`,
      headers: {
        authorization: `Bearer ${token}`,
        'content-type': 'application/octet-stream',
      },
      payload: Buffer.from('MZ'),
    })
    assert.equal(bad.statusCode, 400)

    // 21MB 图片仍必须返回 413（不被 100MB 视频上限放宽影响）
    const bigPng = Buffer.alloc(21 * 1024 * 1024, 1)
    const tooBigImg = await app.inject({
      method: 'POST',
      url: `/v1/storages/object/homework/f/${familyId}/homework/hw-v1/0.png`,
      headers: {
        authorization: `Bearer ${token}`,
        'content-type': 'image/png',
      },
      payload: bigPng,
    })
    assert.equal(tooBigImg.statusCode, 413)
  })
})
