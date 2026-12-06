/**
 * 作业定时二次提醒推送测试。
 *
 * 覆盖：
 *  - 新建带 remind_at 的作业：立即触发首次「新作业」推送，到点后再次触发「作业提醒」推送且仅推一次；
 *  - 编辑作业：remind_at 不变时不重复推；改新时间后重置 remind_sent_at 并可再次到点触发；清空则取消；
 *  - 已完成 / 已软删 / 超过 24 小时陈旧提醒均跳过不推；
 *  - 权限校验：孩子不可写 remind_at，家长不可直接伪造 remind_sent_at；
 *  - 定时提醒遇到失效令牌时自动清理 push_tokens。
 */
import assert from 'node:assert/strict'
import { after, before, beforeEach, describe, it } from 'node:test'
import type { FastifyInstance } from 'fastify'
import { buildApp } from '../src/app.js'
import { migrate } from '../src/db/migrate.js'
import { pool } from '../src/db/pool.js'
import {
  dispatchDueHomeworkReminders,
  setFcmSenderForTest,
  todayDateKey,
  type FcmMessagePayload,
} from '../src/push/fcm.js'

let app: FastifyInstance
let parentToken = ''
let childToken = ''
let familyId = ''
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
    payload: { name: '提醒测试家' },
  })
  assert.equal(famRes.statusCode, 201)
  const famBody = famRes.json() as {
    access_token: string
    family: { id: string; code: string }
  }
  parentToken = famBody.access_token
  familyId = famBody.family.id

  childId = 'child-rem-1'
  const cRes = await app.inject({
    method: 'POST',
    url: '/v1/rdb/rest/children',
    headers: { authorization: `Bearer ${parentToken}` },
    payload: [
      {
        id: childId,
        family_id: familyId,
        name: '小美',
        color_index: 1,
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
    headers: { 'x-device-id': 'pad-rem-1' },
    payload: { code: famBody.family.code, name: '小美' },
  })
  assert.equal(loginRes.statusCode, 200)
  childToken = (loginRes.json() as { access_token: string }).access_token

  const regRes = await app.inject({
    method: 'PUT',
    url: '/v1/push/token',
    headers: {
      authorization: `Bearer ${childToken}`,
      'x-device-id': 'pad-rem-1',
    },
    payload: { token: 'fcm-pad-rem-token', platform: 'android' },
  })
  assert.equal(regRes.statusCode, 200)
})

describe('作业定时二次推送提醒', () => {
  it('到点精准触发一次提醒，修改时间可再次触发，不改时间不误重推', async () => {
    const sent: FcmMessagePayload[] = []
    setFcmSenderForTest(async (payload) => {
      sent.push(payload)
      return { ok: true, status: 200 }
    })

    const today = todayDateKey()
    const baseMs = Math.floor(Date.now() / 60_000) * 60_000
    const firstRemindAt = baseMs + 10 * 60_000

    const createRes = await app.inject({
      method: 'POST',
      url: '/v1/rdb/rest/homework',
      headers: {
        authorization: `Bearer ${parentToken}`,
        prefer: 'return=representation',
      },
      payload: [
        {
          id: 'hw-rem-1',
          child_id: childId,
          family_id: familyId,
          date: today,
          subject: '英语',
          content: '跟读 Unit 5 课文两遍',
          images: [],
          attachments: [],
          remind_at: firstRemindAt,
          is_done: false,
          done_at: null,
          created_at: baseMs,
          updated_at: baseMs,
          is_deleted: false,
        },
      ],
    })
    assert.equal(createRes.statusCode, 201)
    const createdRow = (createRes.json() as Array<Record<string, unknown>>)[0]!
    assert.equal(createdRow['remind_at'], firstRemindAt)
    assert.equal(createdRow['remind_sent_at'], null)

    // 首次新建推送正常发出
    await waitFor(() => sent.length >= 1)
    assert.equal(sent.length, 1)
    assert.equal(sent[0]!.message.notification.title, '新作业 · 英语')

    // 未到点：不触发
    const beforeDue = await dispatchDueHomeworkReminders(undefined, firstRemindAt - 1_000)
    assert.equal(beforeDue, 0)
    assert.equal(sent.length, 1)

    // 到点：触发定时二次提醒
    const onDue = await dispatchDueHomeworkReminders(undefined, firstRemindAt)
    assert.equal(onDue, 1)
    assert.equal(sent.length, 2)

    const rem = sent[1]!.message
    assert.equal(rem.token, 'fcm-pad-rem-token')
    assert.equal(rem.notification.title, '作业提醒 · 英语')
    assert.equal(rem.notification.body, '记得完成：跟读 Unit 5 课文两遍')
    assert.equal(rem.data.type, 'homework_new')
    assert.equal(rem.data.event, 'reminder')
    assert.equal(rem.data.homework_id, 'hw-rem-1')
    assert.equal(rem.data.child_id, childId)
    assert.equal(rem.data.date, today)
    assert.equal(rem.data.subject, '英语')
    assert.equal(rem.android.notification.tag, 'hw_remind:hw-rem-1')
    assert.equal(rem.android.notification.channel_id, 'homework_new')
    assert.equal(rem.android.notification.sound, 'default')

    // 同一时刻重复扫描：幂等不重推
    const repeat = await dispatchDueHomeworkReminders(undefined, firstRemindAt + 5_000)
    assert.equal(repeat, 0)
    assert.equal(sent.length, 2)

    // 仅编辑正文（remind_at 保持不变）：remind_sent_at 必须保留，不误重推
    const editSameRes = await app.inject({
      method: 'PATCH',
      url: '/v1/rdb/rest/homework?id=eq.hw-rem-1',
      headers: {
        authorization: `Bearer ${parentToken}`,
        prefer: 'return=representation',
      },
      payload: {
        content: '跟读 Unit 5 课文三遍',
        remind_at: firstRemindAt,
        updated_at: firstRemindAt + 10_000,
      },
    })
    assert.equal(editSameRes.statusCode, 200)
    const afterSame = (editSameRes.json() as Array<Record<string, unknown>>)[0]!
    assert.equal(afterSame['remind_sent_at'], firstRemindAt)
    assert.equal(
      await dispatchDueHomeworkReminders(undefined, firstRemindAt + 20_000),
      0,
    )
    assert.equal(sent.length, 2)

    // 修改 remind_at 为新的未来时间：remind_sent_at 自动清空，新时间到点再次触发
    const secondRemindAt = firstRemindAt + 30 * 60_000
    const editNewRes = await app.inject({
      method: 'PATCH',
      url: '/v1/rdb/rest/homework?id=eq.hw-rem-1',
      headers: {
        authorization: `Bearer ${parentToken}`,
        prefer: 'return=representation',
      },
      payload: {
        remind_at: secondRemindAt,
        updated_at: firstRemindAt + 30_000,
      },
    })
    assert.equal(editNewRes.statusCode, 200)
    const afterNew = (editNewRes.json() as Array<Record<string, unknown>>)[0]!
    assert.equal(afterNew['remind_at'], secondRemindAt)
    assert.equal(afterNew['remind_sent_at'], null)

    assert.equal(
      await dispatchDueHomeworkReminders(undefined, secondRemindAt - 1_000),
      0,
    )
    assert.equal(await dispatchDueHomeworkReminders(undefined, secondRemindAt), 1)
    assert.equal(sent.length, 3)
    assert.equal(sent[2]!.message.notification.body, '记得完成：跟读 Unit 5 课文三遍')

    // 清空 remind_at：remind_sent_at 也随之清空且不再触发
    const clearRes = await app.inject({
      method: 'PATCH',
      url: '/v1/rdb/rest/homework?id=eq.hw-rem-1',
      headers: {
        authorization: `Bearer ${parentToken}`,
        prefer: 'return=representation',
      },
      payload: {
        remind_at: null,
        updated_at: secondRemindAt + 10_000,
      },
    })
    assert.equal(clearRes.statusCode, 200)
    const afterClear = (clearRes.json() as Array<Record<string, unknown>>)[0]!
    assert.equal(afterClear['remind_at'], null)
    assert.equal(afterClear['remind_sent_at'], null)
  })

  it('已完成、已删除与超过 24 小时陈旧提醒均跳过，且失效令牌自动清理', async () => {
    const sent: FcmMessagePayload[] = []
    setFcmSenderForTest(async (payload) => {
      sent.push(payload)
      if (payload.message.data.event === 'reminder') {
        return { ok: false, status: 404, invalidToken: true, error: 'UNREGISTERED' }
      }
      return { ok: true, status: 200 }
    })

    const today = todayDateKey()
    const now = Math.floor(Date.now() / 60_000) * 60_000
    const dueTime = now + 5 * 60_000

    const insertHw = (id: string, extra: Record<string, unknown>) =>
      app.inject({
        method: 'POST',
        url: '/v1/rdb/rest/homework',
        headers: { authorization: `Bearer ${parentToken}` },
        payload: [
          {
            id,
            child_id: childId,
            family_id: familyId,
            date: today,
            subject: '数学',
            content: `题目 ${id}`,
            images: [],
            attachments: [],
            is_done: false,
            done_at: null,
            created_at: now,
            updated_at: now,
            is_deleted: false,
            ...extra,
          },
        ],
      })

    assert.equal((await insertHw('hw-done', { remind_at: dueTime, is_done: true, done_at: now })).statusCode, 201)
    assert.equal((await insertHw('hw-del', { remind_at: dueTime, is_deleted: true })).statusCode, 201)
    assert.equal((await insertHw('hw-stale', { remind_at: dueTime - 25 * 3600_000 })).statusCode, 201)
    assert.equal((await insertHw('hw-active', { remind_at: dueTime })).statusCode, 201)

    // 等待 3 条非软删新建作业的异步首次推送落完（hw-done / hw-stale / hw-active）
    await waitFor(() => sent.length >= 3)

    const dispatched = await dispatchDueHomeworkReminders(undefined, dueTime)
    assert.equal(dispatched, 1)
    const reminders = sent.filter((p) => p.message.data.event === 'reminder')
    assert.equal(reminders.length, 1)
    assert.equal(reminders[0]!.message.data.homework_id, 'hw-active')

    // 失效令牌应被自动清理
    const leftTokens = await pool.query('SELECT token FROM push_tokens')
    assert.equal(leftTokens.rows.length, 0)
  })

  it('权限边界：孩子不可修改 remind_at，家长不可直接伪造 remind_sent_at', async () => {
    const today = todayDateKey()
    const now = Date.now()

    await app.inject({
      method: 'POST',
      url: '/v1/rdb/rest/homework',
      headers: { authorization: `Bearer ${parentToken}` },
      payload: [
        {
          id: 'hw-acl',
          child_id: childId,
          family_id: familyId,
          date: today,
          subject: '语文',
          content: '默写古诗',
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

    const childTry = await app.inject({
      method: 'PATCH',
      url: '/v1/rdb/rest/homework?id=eq.hw-acl',
      headers: { authorization: `Bearer ${childToken}` },
      payload: { remind_at: now + 60_000 },
    })
    assert.equal(childTry.statusCode, 403)

    const parentTrySent = await app.inject({
      method: 'PATCH',
      url: '/v1/rdb/rest/homework?id=eq.hw-acl',
      headers: { authorization: `Bearer ${parentToken}` },
      payload: { remind_sent_at: now },
    })
    assert.equal(parentTrySent.statusCode, 403)
  })
})
