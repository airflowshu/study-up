/**
 * FCM 推送链路测试。
 *
 * 覆盖令牌登记权限、同设备换令牌去重、连发多科合并覆盖文案与 tag、
 * 历史/软删过滤、死令牌自动清理，以及退出登录/删孩子时的联动解绑。
 */
import assert from 'node:assert/strict'
import { after, before, beforeEach, describe, it } from 'node:test'
import type { FastifyInstance } from 'fastify'
import { buildApp } from '../src/app.js'
import { migrate } from '../src/db/migrate.js'
import { pool } from '../src/db/pool.js'
import {
  setFcmSenderForTest,
  todayDateKey,
  type FcmMessagePayload,
} from '../src/push/fcm.js'

let app: FastifyInstance
let parentToken = ''
let childToken = ''
let childRefresh = ''
let familyId = ''
let familyCode = ''
let childId = ''

const waitFor = async (
  predicate: () => boolean | Promise<boolean>,
  timeoutMs = 1500,
): Promise<void> => {
  const deadline = Date.now() + timeoutMs
  while (Date.now() < deadline) {
    if (await predicate()) return
    await new Promise((r) => setTimeout(r, 20))
  }
}

before(async () => {
  process.env.NODE_ENV = 'test'
  await migrate()
  app = await buildApp({ disableRateLimit: true, disableStatic: true })
  await app.ready()
})

after(async () => {
  setFcmSenderForTest(null)
  await app.close()
  await pool.end()
})

beforeEach(async () => {
  setFcmSenderForTest(null)
  await pool.query(
    `TRUNCATE push_tokens, homework_sessions, homework, children, families, sessions, app_releases CASCADE`,
  )

  const famRes = await app.inject({
    method: 'POST',
    url: '/auth/v1/families',
    payload: { name: '测试家庭' },
  })
  assert.equal(famRes.statusCode, 201)
  const famBody = famRes.json() as {
    access_token: string
    family: { id: string; code: string }
  }
  parentToken = famBody.access_token
  familyId = famBody.family.id
  familyCode = famBody.family.code

  childId = 'child-a'
  const cRes = await app.inject({
    method: 'POST',
    url: '/v1/rdb/rest/children',
    headers: { authorization: `Bearer ${parentToken}` },
    payload: [
      {
        id: childId,
        family_id: familyId,
        name: '小明',
        color_index: 0,
        created_at: Date.now(),
        updated_at: Date.now(),
        is_deleted: false,
      },
    ],
  })
  assert.equal(cRes.statusCode, 201)

  const loginRes = await app.inject({
    method: 'POST',
    url: '/auth/v1/signin/child',
    headers: { 'x-device-id': 'tablet-1' },
    payload: { code: familyCode, name: '小明' },
  })
  assert.equal(loginRes.statusCode, 200)
  const loginBody = loginRes.json() as {
    access_token: string
    refresh_token: string
  }
  childToken = loginBody.access_token
  childRefresh = loginBody.refresh_token
})

describe('推送令牌管理', () => {
  it('拒绝未登录和家长身份登记，仅允许孩子端登记并按设备去重', async () => {
    const anon = await app.inject({
      method: 'PUT',
      url: '/v1/push/token',
      payload: { token: 'fcm-token-1' },
    })
    assert.equal(anon.statusCode, 401)

    const parentTry = await app.inject({
      method: 'PUT',
      url: '/v1/push/token',
      headers: { authorization: `Bearer ${parentToken}` },
      payload: { token: 'fcm-token-parent' },
    })
    assert.equal(parentTry.statusCode, 403)

    const first = await app.inject({
      method: 'PUT',
      url: '/v1/push/token',
      headers: {
        authorization: `Bearer ${childToken}`,
        'x-device-id': 'tablet-1',
      },
      payload: { token: 'fcm-token-old', platform: 'android' },
    })
    assert.equal(first.statusCode, 200)

    // 同设备轮换新 token：旧 token 应被自动清理
    const second = await app.inject({
      method: 'PUT',
      url: '/v1/push/token',
      headers: {
        authorization: `Bearer ${childToken}`,
        'x-device-id': 'tablet-1',
      },
      payload: { token: 'fcm-token-new', platform: 'android' },
    })
    assert.equal(second.statusCode, 200)

    const rows = (await pool.query<{ token: string; child_id: string }>(
      'SELECT token, child_id FROM push_tokens',
    )).rows
    assert.deepEqual(rows, [{ token: 'fcm-token-new', child_id: childId }])

    // 主动注销
    const del = await app.inject({
      method: 'DELETE',
      url: '/v1/push/token',
      headers: {
        authorization: `Bearer ${childToken}`,
        'x-device-id': 'tablet-1',
      },
      payload: { token: 'fcm-token-new' },
    })
    assert.equal(del.statusCode, 204)
    const afterDel = await pool.query('SELECT token FROM push_tokens')
    assert.equal(afterDel.rows.length, 0)
  })

  it('孩子退出登录与家长软删孩子均会自动解绑推送令牌', async () => {
    await app.inject({
      method: 'PUT',
      url: '/v1/push/token',
      headers: {
        authorization: `Bearer ${childToken}`,
        'x-device-id': 'tablet-1',
      },
      payload: { token: 'fcm-token-signout' },
    })

    const out = await app.inject({
      method: 'POST',
      url: '/auth/v1/signout',
      payload: { refresh_token: childRefresh },
    })
    assert.equal(out.statusCode, 204)

    const leftAfterSignout = await pool.query('SELECT token FROM push_tokens')
    assert.equal(leftAfterSignout.rows.length, 0)

    // 重新登录并登记，测家长软删孩子自动清理
    const relogin = await app.inject({
      method: 'POST',
      url: '/auth/v1/signin/child',
      headers: { 'x-device-id': 'tablet-1' },
      payload: { code: familyCode, name: '小明' },
    })
    const newChildToken = (relogin.json() as { access_token: string }).access_token
    await app.inject({
      method: 'PUT',
      url: '/v1/push/token',
      headers: {
        authorization: `Bearer ${newChildToken}`,
        'x-device-id': 'tablet-1',
      },
      payload: { token: 'fcm-token-delete-child' },
    })

    const patchChild = await app.inject({
      method: 'PATCH',
      url: `/v1/rdb/rest/children?id=eq.${childId}`,
      headers: { authorization: `Bearer ${parentToken}` },
      payload: { is_deleted: true, updated_at: Date.now() },
    })
    assert.equal(patchChild.statusCode, 200)

    await waitFor(async () => {
      const q = await pool.query('SELECT token FROM push_tokens')
      return q.rows.length === 0
    })
    const leftAfterDelete = await pool.query('SELECT token FROM push_tokens')
    assert.equal(leftAfterDelete.rows.length, 0)
  })
})

describe('新作业 FCM 推送与连发合并覆盖', () => {
  it('连发多科共用同一 tag 覆盖合并，并指向最新作业详情', async () => {
    const sent: FcmMessagePayload[] = []
    setFcmSenderForTest(async (payload) => {
      sent.push(payload)
      return { ok: true, status: 200 }
    })

    await app.inject({
      method: 'PUT',
      url: '/v1/push/token',
      headers: {
        authorization: `Bearer ${childToken}`,
        'x-device-id': 'tablet-1',
      },
      payload: { token: 'fcm-tablet-token' },
    })

    const today = todayDateKey()
    const now = Date.now()

    // 第 1 科：数学
    const r1 = await app.inject({
      method: 'POST',
      url: '/v1/rdb/rest/homework',
      headers: { authorization: `Bearer ${parentToken}` },
      payload: [
        {
          id: 'hw-math-1',
          child_id: childId,
          family_id: familyId,
          date: today,
          subject: '数学',
          content: '[图1] 练习册第 18 页第 1~4 题',
          images: ['f/img1.jpg'],
          attachments: [],
          is_done: false,
          done_at: null,
          created_at: now,
          updated_at: now,
          is_deleted: false,
        },
      ],
    })
    assert.equal(r1.statusCode, 201)
    await waitFor(() => sent.length >= 1)

    assert.equal(sent.length, 1)
    const first = sent[0]!.message
    assert.equal(first.token, 'fcm-tablet-token')
    assert.equal(first.notification.title, '新作业 · 数学')
    assert.equal(first.notification.body, '练习册第 18 页第 1~4 题')
    assert.equal(first.data.homework_id, 'hw-math-1')
    assert.equal(first.data.child_id, childId)
    assert.equal(first.data.date, today)
    assert.equal(first.data.subject, '数学')
    assert.equal(first.data.merged_count, '1')
    assert.equal(first.android.priority, 'HIGH')
    assert.equal(first.android.notification.channel_id, 'homework_new')
    assert.equal(first.android.notification.tag, `hw:${childId}:${today}`)

    // 第 2 科：英语（1 分钟内连发）→ 必须同 tag 覆盖，标题合并，落点指向最新英语作业
    const r2 = await app.inject({
      method: 'POST',
      url: '/v1/rdb/rest/homework',
      headers: { authorization: `Bearer ${parentToken}` },
      payload: [
        {
          id: 'hw-eng-2',
          child_id: childId,
          family_id: familyId,
          date: today,
          subject: '英语',
          content: '背诵 Unit 3 单词并朗读课文',
          images: [],
          attachments: [],
          is_done: false,
          done_at: null,
          created_at: now + 30_000,
          updated_at: now + 30_000,
          is_deleted: false,
        },
      ],
    })
    assert.equal(r2.statusCode, 201)
    await waitFor(() => sent.length >= 2)

    assert.equal(sent.length, 2)
    const second = sent[1]!.message
    assert.equal(second.android.notification.tag, first.android.notification.tag)
    assert.equal(second.android.collapse_key, first.android.collapse_key)
    assert.equal(second.notification.title, '新作业 · 数学、英语（共 2 条）')
    assert.equal(second.notification.body, '最新 英语：背诵 Unit 3 单词并朗读课文')
    assert.equal(second.data.homework_id, 'hw-eng-2')
    assert.equal(second.data.merged_count, '2')

    // 编辑已有作业（PATCH）不触发新作业推送
    const patchRes = await app.inject({
      method: 'PATCH',
      url: '/v1/rdb/rest/homework?id=eq.hw-eng-2',
      headers: { authorization: `Bearer ${parentToken}` },
      payload: { content: '背诵 Unit 3 单词', updated_at: now + 60_000 },
    })
    assert.equal(patchRes.statusCode, 200)
    await new Promise((r) => setTimeout(r, 80))
    assert.equal(sent.length, 2)

    // 补录过去日期或软删作业不触发推送
    const pastRes = await app.inject({
      method: 'POST',
      url: '/v1/rdb/rest/homework',
      headers: { authorization: `Bearer ${parentToken}` },
      payload: [
        {
          id: 'hw-past',
          child_id: childId,
          family_id: familyId,
          date: '2020-01-01',
          subject: '语文',
          content: '补录历史作业',
          images: [],
          attachments: [],
          is_done: false,
          done_at: null,
          created_at: now + 90_000,
          updated_at: now + 90_000,
          is_deleted: false,
        },
        {
          id: 'hw-deleted',
          child_id: childId,
          family_id: familyId,
          date: today,
          subject: '科学',
          content: '已删',
          images: [],
          attachments: [],
          is_done: false,
          done_at: null,
          created_at: now + 90_000,
          updated_at: now + 90_000,
          is_deleted: true,
        },
      ],
    })
    assert.equal(pastRes.statusCode, 201)
    await new Promise((r) => setTimeout(r, 80))
    assert.equal(sent.length, 2)
  })

  it('FCM 返回失效令牌时自动从数据库清理', async () => {
    setFcmSenderForTest(async () => ({
      ok: false,
      status: 404,
      invalidToken: true,
      error: 'UNREGISTERED',
    }))

    await app.inject({
      method: 'PUT',
      url: '/v1/push/token',
      headers: {
        authorization: `Bearer ${childToken}`,
        'x-device-id': 'tablet-dead',
      },
      payload: { token: 'fcm-dead-token' },
    })

    const today = todayDateKey()
    const now = Date.now()
    const r = await app.inject({
      method: 'POST',
      url: '/v1/rdb/rest/homework',
      headers: { authorization: `Bearer ${parentToken}` },
      payload: [
        {
          id: 'hw-dead-1',
          child_id: childId,
          family_id: familyId,
          date: today,
          subject: '语文',
          content: '朗读课文',
          images: [],
          attachments: [],
          is_done: false,
          done_at: null,
          created_at: now,
          updated_at: now,
          is_deleted: false,
        },
      ],
    })
    assert.equal(r.statusCode, 201)

    await waitFor(async () => {
      const q = await pool.query('SELECT token FROM push_tokens')
      return q.rows.length === 0
    })
    const left = await pool.query('SELECT token FROM push_tokens')
    assert.equal(left.rows.length, 0)
  })
})
