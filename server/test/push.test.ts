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
let parentRefresh = ''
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
    refresh_token: string
    family: { id: string; code: string }
  }
  parentToken = famBody.access_token
  parentRefresh = famBody.refresh_token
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
  it('拒绝未登录登记，支持孩子端与家长端分别登记并按设备去重', async () => {
    const anon = await app.inject({
      method: 'PUT',
      url: '/v1/push/token',
      payload: { token: 'fcm-token-1' },
    })
    assert.equal(anon.statusCode, 401)

    // 家长端可登记推送令牌（role='parent', child_id=NULL）
    const parentReg = await app.inject({
      method: 'PUT',
      url: '/v1/push/token',
      headers: {
        authorization: `Bearer ${parentToken}`,
        'x-device-id': 'parent-phone-1',
      },
      payload: { token: 'fcm-token-parent', platform: 'android' },
    })
    assert.equal(parentReg.statusCode, 200)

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

    const rows = (await pool.query<{ token: string; role: string; child_id: string | null }>(
      'SELECT token, role, child_id FROM push_tokens ORDER BY role ASC',
    )).rows
    assert.deepEqual(rows, [
      { token: 'fcm-token-new', role: 'child', child_id: childId },
      { token: 'fcm-token-parent', role: 'parent', child_id: null },
    ])

    // 主动注销孩子端令牌不影响家长端令牌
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
    const afterDel = await pool.query<{ token: string; role: string }>(
      'SELECT token, role FROM push_tokens',
    )
    assert.deepEqual(afterDel.rows, [{ token: 'fcm-token-parent', role: 'parent' }])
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

describe('孩子完成作业反向 FCM 推送家长端', () => {
  it('孩子打勾完成时推家长端并汇总进度，重复提交与取消勾选不误推', async () => {
    const sent: FcmMessagePayload[] = []
    setFcmSenderForTest(async (payload) => {
      sent.push(payload)
      return { ok: true, status: 200 }
    })

    // 同时登记孩子端与家长端令牌，验证角色精准隔离
    await app.inject({
      method: 'PUT',
      url: '/v1/push/token',
      headers: {
        authorization: `Bearer ${childToken}`,
        'x-device-id': 'tablet-1',
      },
      payload: { token: 'fcm-child-only' },
    })
    await app.inject({
      method: 'PUT',
      url: '/v1/push/token',
      headers: {
        authorization: `Bearer ${parentToken}`,
        'x-device-id': 'parent-phone-1',
      },
      payload: { token: 'fcm-parent-1' },
    })

    const today = todayDateKey()
    const now = Date.now()

    // 家长布置两条今日作业（会推给孩子端 2 次）
    await app.inject({
      method: 'POST',
      url: '/v1/rdb/rest/homework',
      headers: { authorization: `Bearer ${parentToken}` },
      payload: [
        {
          id: 'hw-done-1',
          child_id: childId,
          family_id: familyId,
          date: today,
          subject: '数学',
          content: '口算题卡第 5 页',
          images: [],
          attachments: [],
          is_done: false,
          done_at: null,
          created_at: now,
          updated_at: now,
          is_deleted: false,
        },
        {
          id: 'hw-done-2',
          child_id: childId,
          family_id: familyId,
          date: today,
          subject: '英语',
          content: '朗读 Unit 2',
          images: [],
          attachments: [],
          is_done: false,
          done_at: null,
          created_at: now + 1000,
          updated_at: now + 1000,
          is_deleted: false,
        },
      ],
    })
    await waitFor(() => sent.length >= 1)
    // 清空新作业推送，专测反向完成推送
    sent.length = 0

    // 1. 孩子完成第 1 科（数学）：应仅推送给家长端，且展示 1/2 进度
    const done1 = await app.inject({
      method: 'PATCH',
      url: '/v1/rdb/rest/homework?id=eq.hw-done-1',
      headers: { authorization: `Bearer ${childToken}` },
      payload: { is_done: true, done_at: now + 5000 },
    })
    assert.equal(done1.statusCode, 200)
    await waitFor(() => sent.length >= 1)

    assert.equal(sent.length, 1)
    const msg1 = sent[0]!.message
    assert.equal(msg1.token, 'fcm-parent-1')
    assert.equal(msg1.data.type, 'homework_done')
    assert.equal(msg1.data.homework_id, 'hw-done-1')
    assert.equal(msg1.data.child_id, childId)
    assert.equal(msg1.data.child_name, '小明')
    assert.equal(msg1.data.merged_count, '1')
    assert.equal(msg1.data.total_count, '2')
    assert.equal(msg1.notification.title, '小明已完成 · 数学（1/2）')
    assert.equal(msg1.notification.body, '口算题卡第 5 页')
    assert.equal(msg1.android.notification.channel_id, 'homework_done')
    assert.equal(msg1.android.notification.tag, `hw_done:${childId}:${today}`)
    assert.equal(msg1.android.notification.proxy, 'ALLOW')

    // 2. 重复 PATCH is_done=true（如网络重试）不得重复推送
    const dupDone = await app.inject({
      method: 'PATCH',
      url: '/v1/rdb/rest/homework?id=eq.hw-done-1',
      headers: { authorization: `Bearer ${childToken}` },
      payload: { is_done: true, done_at: now + 6000 },
    })
    assert.equal(dupDone.statusCode, 200)
    await new Promise((r) => setTimeout(r, 80))
    assert.equal(sent.length, 1)

    // 3. 孩子取消打勾（is_done=false）不推送
    const undone = await app.inject({
      method: 'PATCH',
      url: '/v1/rdb/rest/homework?id=eq.hw-done-1',
      headers: { authorization: `Bearer ${childToken}` },
      payload: { is_done: false, done_at: null },
    })
    assert.equal(undone.statusCode, 200)
    await new Promise((r) => setTimeout(r, 80))
    assert.equal(sent.length, 1)

    // 重新勾选第 1 科后再完成第 2 科 → 全部完成（同 tag 覆盖合并）
    await app.inject({
      method: 'PATCH',
      url: '/v1/rdb/rest/homework?id=eq.hw-done-1',
      headers: { authorization: `Bearer ${childToken}` },
      payload: { is_done: true, done_at: now + 7000 },
    })
    await waitFor(() => sent.length >= 2)

    await app.inject({
      method: 'PATCH',
      url: '/v1/rdb/rest/homework?id=eq.hw-done-2',
      headers: { authorization: `Bearer ${childToken}` },
      payload: { is_done: true, done_at: now + 8000 },
    })
    await waitFor(() => sent.length >= 3)

    const msgAll = sent[2]!.message
    assert.equal(msgAll.token, 'fcm-parent-1')
    assert.equal(msgAll.android.notification.tag, msg1.android.notification.tag)
    assert.equal(msgAll.notification.title, '小明已完成全部作业（共 2 项）')
    assert.equal(msgAll.notification.body, '刚完成 英语：朗读 Unit 2')
    assert.equal(msgAll.data.homework_id, 'hw-done-2')
    assert.equal(msgAll.data.merged_count, '2')
    assert.equal(msgAll.data.total_count, '2')

    // 家长退出登录会自动解绑家长设备令牌
    const parentOut = await app.inject({
      method: 'POST',
      url: '/auth/v1/signout',
      payload: { refresh_token: parentRefresh },
    })
    assert.equal(parentOut.statusCode, 204)
    const remainingParent = await pool.query(
      "SELECT token FROM push_tokens WHERE role = 'parent'",
    )
    assert.equal(remainingParent.rows.length, 0)
  })
})
