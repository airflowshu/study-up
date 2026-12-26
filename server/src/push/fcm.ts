/**
 * FCM HTTP v1 推送客户端与作业通知编排。
 *
 * 刻意不引入 `firebase-admin` 全家桶：
 * 本服务跑在 4GB 内存的 NAS 上，进程常驻内存仅二十多 MB。
 * Node 22 原生自带 `node:crypto` 和 `fetch`，用不到百行代码就能完成
 * Service Account RS256 签发 → OAuth2 换票（内存缓存 55 分钟）→
 * 调 FCM HTTP v1 API，零外部依赖、几乎零内存增量。
 *
 * 通知合并策略（按用户约定）：
 * - 同一孩子同一天的作业共用同一个 Android `tag`（`hw:<childId>:<date>`）
 *   与 `collapse_key`：连发语文、数学、英语时，系统通知栏自动合并覆盖成 1 条，
 *   不连环刷屏；标题同时展示最近 15 分钟内连发的学科列表。
 * - `data.homework_id` 永远指向最新那条新作业，孩子点开通知后客户端强制同步并
 *   直接跳进该条新作业的详情页。
 */
import { createHash, createSign } from 'node:crypto'
import { readFileSync } from 'node:fs'
import type { FastifyBaseLogger } from 'fastify'
import { pool } from '../db/pool.js'

const OAUTH_TOKEN_URL = 'https://oauth2.googleapis.com/token'
const FCM_SCOPE = 'https://www.googleapis.com/auth/firebase.messaging'
const ANDROID_CHANNEL_ID = 'homework_new'
const ANDROID_DONE_CHANNEL_ID = 'homework_done'
/** 同一孩子同一天连发多科时的标题汇总窗口（15 分钟）。 */
const MERGE_WINDOW_MS = 15 * 60 * 1000
/** 超过该时长仍未触发的历史提醒不再补推，避免旧作业被取消勾选后突然冒出几天前的提醒。 */
const REMINDER_MAX_STALE_MS = 24 * 60 * 60 * 1000

export interface FcmCredentials {
  projectId: string
  clientEmail: string
  privateKey: string
}

export interface FcmMessagePayload {
  message: {
    token: string
    notification: {
      title: string
      body: string
    }
    data: {
      type: 'homework_new' | 'homework_done'
      event?: 'new' | 'reminder' | 'done'
      homework_id: string
      child_id: string
      date: string
      subject: string
      merged_count: string
      total_count?: string
      child_name?: string
    }
    android: {
      priority: 'HIGH'
      ttl: string
      collapse_key: string
      notification: {
        channel_id: string
        tag: string
        sound: string
        /**
         * FCM 官方代理通知：允许 GMS 通过 Android Notification Delegation 直接代发通知，
         * 无需先解冻/拉起 App 进程。可显著解决澎湃 OS 国行版 Greezer 墓碑冻结拦截
         * `com.google.android.c2dm.intent.RECEIVE` 广播导致后台收不到弹窗的问题。
         * App 在前台时仍按原有机制走 `onMessage` 回调。
         */
        proxy?: 'ALLOW' | 'DENY' | 'IF_PRIORITY_LOWERED'
      }
    }
  }
}

export interface FcmSendOutcome {
  ok: boolean
  /** true 表示令牌已永久失效（卸载/轮换），应从 push_tokens 清理。 */
  invalidToken?: boolean
  status?: number
  error?: string
}

export type FcmSender = (
  payload: FcmMessagePayload,
  creds: FcmCredentials,
) => Promise<FcmSendOutcome>

export interface HomeworkRowForPush {
  id: string
  child_id: string
  family_id: string
  date: string
  subject: string
  content: string
  images?: unknown
  attachments?: unknown
  created_at: number | string
  is_deleted?: boolean
}

function base64Url(input: Buffer | string): string {
  const buf = typeof input === 'string' ? Buffer.from(input, 'utf8') : input
  return buf.toString('base64url')
}

function parseServiceAccountJson(raw: string): FcmCredentials | null {
  const trimmed = raw.trim()
  if (!trimmed) return null

  let text = trimmed
  if (!text.startsWith('{')) {
    try {
      text = Buffer.from(trimmed, 'base64').toString('utf8').trim()
    } catch {
      return null
    }
  }
  try {
    const obj = JSON.parse(text) as Record<string, unknown>
    const projectId = typeof obj['project_id'] === 'string' ? obj['project_id'].trim() : ''
    const clientEmail =
      typeof obj['client_email'] === 'string' ? obj['client_email'].trim() : ''
    const privateKey =
      typeof obj['private_key'] === 'string'
        ? obj['private_key'].replace(/\\n/g, '\n').trim()
        : ''
    if (!projectId || !clientEmail || !privateKey) return null
    return { projectId, clientEmail, privateKey }
  } catch {
    return null
  }
}

/**
 * 读取 FCM 服务账号凭据。支持三种配置方式（按优先级）：
 *  1. FCM_SERVICE_ACCOUNT_JSON（原始 JSON 或 base64 编码 JSON）
 *  2. FCM_SERVICE_ACCOUNT_PATH（容器内 JSON 文件路径）
 *  3. FCM_PROJECT_ID + FCM_CLIENT_EMAIL + FCM_PRIVATE_KEY
 *
 * 任一未配齐时返回 null，推送功能自动静默关闭，不影响其它接口运行。
 */
export function loadFcmCredentials(): FcmCredentials | null {
  const rawJson = process.env.FCM_SERVICE_ACCOUNT_JSON
  if (rawJson && rawJson.trim()) {
    return parseServiceAccountJson(rawJson)
  }

  const filePath = process.env.FCM_SERVICE_ACCOUNT_PATH
  if (filePath && filePath.trim()) {
    try {
      return parseServiceAccountJson(readFileSync(filePath.trim(), 'utf8'))
    } catch {
      return null
    }
  }

  const projectId = (process.env.FCM_PROJECT_ID ?? '').trim()
  const clientEmail = (process.env.FCM_CLIENT_EMAIL ?? '').trim()
  const privateKey = (process.env.FCM_PRIVATE_KEY ?? '')
    .replace(/\\n/g, '\n')
    .trim()
  if (!projectId || !clientEmail || !privateKey) return null
  return { projectId, clientEmail, privateKey }
}

export function isFcmConfigured(): boolean {
  return loadFcmCredentials() !== null
}

// ---------------- OAuth2 Access Token 缓存 ----------------

interface CachedAccessToken {
  key: string
  token: string
  expiresAtMs: number
}

let cachedToken: CachedAccessToken | null = null
let tokenInFlight: Promise<string> | null = null

export function resetFcmTokenCache(): void {
  cachedToken = null
  tokenInFlight = null
}

function signServiceAccountJwt(creds: FcmCredentials, nowSec: number): string {
  const header = base64Url(JSON.stringify({ alg: 'RS256', typ: 'JWT' }))
  const claims = base64Url(
    JSON.stringify({
      iss: creds.clientEmail,
      scope: FCM_SCOPE,
      aud: OAUTH_TOKEN_URL,
      iat: nowSec,
      exp: nowSec + 3600,
    }),
  )
  const input = `${header}.${claims}`
  const signer = createSign('RSA-SHA256')
  signer.update(input)
  signer.end()
  const sig = signer.sign(creds.privateKey)
  return `${input}.${base64Url(sig)}`
}

async function getAccessToken(creds: FcmCredentials): Promise<string> {
  const cacheKey = `${creds.projectId}:${creds.clientEmail}`
  const now = Date.now()
  if (
    cachedToken &&
    cachedToken.key === cacheKey &&
    now < cachedToken.expiresAtMs - 5 * 60 * 1000
  ) {
    return cachedToken.token
  }

  if (tokenInFlight) return tokenInFlight

  tokenInFlight = (async () => {
    const assertion = signServiceAccountJwt(creds, Math.floor(Date.now() / 1000))
    const body = new URLSearchParams({
      grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer',
      assertion,
    })

    const res = await fetch(OAUTH_TOKEN_URL, {
      method: 'POST',
      headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
      body: body.toString(),
      signal: AbortSignal.timeout(10_000),
    })

    if (!res.ok) {
      const text = await res.text().catch(() => '')
      throw new Error(`FCM OAuth2 换票失败（HTTP ${res.status}）：${text.slice(0, 200)}`)
    }

    const json = (await res.json()) as {
      access_token?: unknown
      expires_in?: unknown
    }
    if (typeof json.access_token !== 'string' || !json.access_token) {
      throw new Error('FCM OAuth2 返回缺少 access_token')
    }
    const expiresIn =
      typeof json.expires_in === 'number' && Number.isFinite(json.expires_in)
        ? json.expires_in
        : 3600

    cachedToken = {
      key: cacheKey,
      token: json.access_token,
      expiresAtMs: Date.now() + expiresIn * 1000,
    }
    return json.access_token
  })().finally(() => {
    tokenInFlight = null
  })

  return tokenInFlight
}

function isPermanentTokenError(status: number, rawBody: string): boolean {
  if (status === 404) return true
  try {
    const parsed = JSON.parse(rawBody) as {
      error?: {
        status?: unknown
        message?: unknown
        details?: Array<{ errorCode?: unknown }>
      }
    }
    const err = parsed.error
    if (!err) return false
    if (err.status === 'NOT_FOUND') return true
    if (Array.isArray(err.details)) {
      if (err.details.some((d) => d.errorCode === 'UNREGISTERED')) return true
    }
    if (
      err.status === 'INVALID_ARGUMENT' &&
      typeof err.message === 'string' &&
      /registration token/i.test(err.message)
    ) {
      return true
    }
  } catch {
    // 非 JSON 响应按临时错误处理，不误删令牌
  }
  return false
}

async function defaultSendFcm(
  payload: FcmMessagePayload,
  creds: FcmCredentials,
): Promise<FcmSendOutcome> {
  const accessToken = await getAccessToken(creds)
  const url = `https://fcm.googleapis.com/v1/projects/${encodeURIComponent(creds.projectId)}/messages:send`
  const res = await fetch(url, {
    method: 'POST',
    headers: {
      Authorization: `Bearer ${accessToken}`,
      'Content-Type': 'application/json; charset=utf-8',
    },
    body: JSON.stringify(payload),
    signal: AbortSignal.timeout(10_000),
  })

  if (res.ok) return { ok: true, status: res.status }

  const rawBody = await res.text().catch(() => '')
  // OAuth2 令牌意外提前失效时清缓存，留给下一次重试自动刷新
  if (res.status === 401) {
    resetFcmTokenCache()
  }
  return {
    ok: false,
    status: res.status,
    invalidToken: isPermanentTokenError(res.status, rawBody),
    error: rawBody.slice(0, 300),
  }
}

let customSender: FcmSender | null = null

/** 仅测试用：拦截真正外发的 FCM HTTP 请求。 */
export function setFcmSenderForTest(sender: FcmSender | null): void {
  customSender = sender
}

// ---------------- 文案与合并编排 ----------------

/** 按北京时间（Asia/Shanghai）取今天 YYYY-MM-DD。 */
export function todayDateKey(now: Date = new Date()): string {
  const parts = new Intl.DateTimeFormat('en-CA', {
    timeZone: 'Asia/Shanghai',
    year: 'numeric',
    month: '2-digit',
    day: '2-digit',
  }).formatToParts(now)
  const y = parts.find((p) => p.type === 'year')?.value ?? '1970'
  const m = parts.find((p) => p.type === 'month')?.value ?? '01'
  const d = parts.find((p) => p.type === 'day')?.value ?? '01'
  return `${y}-${m}-${d}`
}

function formatDateSuffix(date: string, today: string): string {
  if (!date || date === today) return ''
  const match = /^(\d{4})-(\d{2})-(\d{2})$/.exec(date)
  if (!match) return `（${date}）`
  const month = Number(match[2])
  const day = Number(match[3])
  return `（${month}月${day}日）`
}

function hasRichMedia(hw: HomeworkRowForPush): boolean {
  if (Array.isArray(hw.images) && hw.images.some((x) => typeof x === 'string' && x.length > 0)) {
    return true
  }
  if (Array.isArray(hw.attachments) && hw.attachments.length > 0) {
    return true
  }
  return false
}

function hasVideoAttachment(hw: HomeworkRowForPush): boolean {
  if (!Array.isArray(hw.attachments)) return false
  return hw.attachments.some((item) => {
    if (!item || typeof item !== 'object') return false
    const a = item as Record<string, unknown>
    const mime = typeof a['mime'] === 'string' ? a['mime'].toLowerCase() : ''
    const name = typeof a['name'] === 'string' ? a['name'].toLowerCase() : ''
    return mime.startsWith('video/') || /\.(mp4|mov|webm|m4v|3gp)$/.test(name)
  })
}

function buildExcerpt(hw: HomeworkRowForPush): string {
  const cleaned = (hw.content ?? '')
    .replace(/\[图\d+\]/g, '')
    .replace(/\s+/g, ' ')
    .trim()
  if (cleaned.length > 0) {
    return cleaned.length <= 60 ? cleaned : `${cleaned.slice(0, 60)}…`
  }
  if (hasVideoAttachment(hw)) return '含视频，点击查看详情'
  return hasRichMedia(hw) ? '含图片或附件，点击查看详情' : '点击查看作业详情'
}

function collapseKeyOf(childId: string, date: string): string {
  const digest = createHash('sha1').update(`${childId}:${date}`).digest('hex').slice(0, 16)
  return `hw_${digest}`
}

function reminderCollapseKeyOf(homeworkId: string): string {
  const digest = createHash('sha1').update(homeworkId).digest('hex').slice(0, 16)
  return `hw_rem_${digest}`
}

function doneCollapseKeyOf(childId: string, date: string): string {
  const digest = createHash('sha1').update(`done:${childId}:${date}`).digest('hex').slice(0, 16)
  return `hw_done_${digest}`
}

/**
 * 构造孩子完成作业后的家长端 FCM 通知负载。
 *
 * - 同一孩子同一天的完成通知共用 Android `tag`（`hw_done:<childId>:<date>`）与 `collapse_key`：
 *   孩子连续勾选多科时，家长通知栏就地刷新进度（如 `1/3` → `2/3` → `已完成全部作业（共 3 项）`），不刷屏。
 * - `data.homework_id` 指向刚完成的这一条作业，家长点开通知直接切到对应孩子并打开作业详情。
 */
export function buildHomeworkDoneNotification(
  hw: HomeworkRowForPush,
  childName: string,
  progress: { doneCount: number; totalCount: number },
  token: string,
  today: string = todayDateKey(),
): FcmMessagePayload {
  const name = childName.trim() || '孩子'
  const subject = (hw.subject || '作业').trim()
  const dateSuffix = formatDateSuffix(hw.date, today)
  const excerpt = buildExcerpt(hw)
  const totalCount = Math.max(progress.totalCount, 1)
  const doneCount = Math.min(Math.max(progress.doneCount, 1), totalCount)
  const allDone = doneCount >= totalCount

  let title: string
  let body: string
  if (allDone && totalCount > 1) {
    title = `${name}已完成全部作业（共 ${totalCount} 项）${dateSuffix}`
    body = `刚完成 ${subject}：${excerpt}`
  } else if (allDone) {
    title = `${name}已完成 · ${subject}${dateSuffix}`
    body = `${hw.date === today ? '今日作业已全部完成' : '当日作业已全部完成'} · ${excerpt}`
  } else {
    title = `${name}已完成 · ${subject}（${doneCount}/${totalCount}）${dateSuffix}`
    body = excerpt
  }

  return {
    message: {
      token,
      notification: { title, body },
      data: {
        type: 'homework_done',
        event: 'done',
        homework_id: hw.id,
        child_id: hw.child_id,
        date: hw.date,
        subject,
        merged_count: String(doneCount),
        total_count: String(totalCount),
        child_name: name,
      },
      android: {
        priority: 'HIGH',
        ttl: '86400s',
        collapse_key: doneCollapseKeyOf(hw.child_id, hw.date),
        notification: {
          channel_id: ANDROID_DONE_CHANNEL_ID,
          tag: `hw_done:${hw.child_id}:${hw.date}`,
          sound: 'default',
          proxy: 'ALLOW',
        },
      },
    },
  }
}

/**
 * 构造单条作业的定时二次提醒 FCM 负载。
 *
 * - `data.type` 沿用 `'homework_new'` 并附带 `event: 'reminder'`：
 *   已安装的旧版孩子端 App（v1.2.2+）无需升级即可识别点击跳转，直接打开对应作业详情；
 * - Android `tag` 使用按作业独立的 `hw_remind:<id>`：既不会被早前的「新作业」通知静默吃掉提示音，
 *   同一时刻设了多科提醒时也能各自独立展示。
 */
export function buildHomeworkReminderNotification(
  hw: HomeworkRowForPush,
  token: string,
  today: string = todayDateKey(),
): FcmMessagePayload {
  const subject = (hw.subject || '作业').trim()
  const dateSuffix = formatDateSuffix(hw.date, today)
  const excerpt = buildExcerpt(hw)
  return {
    message: {
      token,
      notification: {
        title: `作业提醒 · ${subject}${dateSuffix}`,
        body: `记得完成：${excerpt}`,
      },
      data: {
        type: 'homework_new',
        event: 'reminder',
        homework_id: hw.id,
        child_id: hw.child_id,
        date: hw.date,
        subject,
        merged_count: '1',
      },
      android: {
        priority: 'HIGH',
        ttl: '86400s',
        collapse_key: reminderCollapseKeyOf(hw.id),
        notification: {
          channel_id: ANDROID_CHANNEL_ID,
          tag: `hw_remind:${hw.id}`,
          sound: 'default',
          proxy: 'ALLOW',
        },
      },
    },
  }
}

export function buildHomeworkNotification(
  latest: HomeworkRowForPush,
  recentRows: Array<{ id: string; subject: string }>,
  token: string,
  today: string = todayDateKey(),
): FcmMessagePayload {
  // 把最新这条确保放进列表（防客户端时钟偏移导致查询窗口漏掉自己）
  const merged = [...recentRows]
  if (!merged.some((r) => r.id === latest.id)) {
    merged.push({ id: latest.id, subject: latest.subject })
  }

  const recentCount = merged.length
  const subjects: string[] = []
  for (const r of merged) {
    const s = (r.subject || '作业').trim()
    if (!subjects.includes(s)) subjects.push(s)
  }

  const latestSubject = (latest.subject || '作业').trim()
  const dateSuffix = formatDateSuffix(latest.date, today)
  const excerpt = buildExcerpt(latest)

  let title: string
  let body: string
  if (recentCount <= 1) {
    title = `新作业 · ${latestSubject}${dateSuffix}`
    body = excerpt
  } else {
    const subjectSummary =
      subjects.length <= 3
        ? subjects.join('、')
        : `${subjects.slice(0, 3).join('、')}等`
    title = `新作业 · ${subjectSummary}（共 ${recentCount} 条）${dateSuffix}`
    body = `最新 ${latestSubject}：${excerpt}`
  }

  const tag = `hw:${latest.child_id}:${latest.date}`

  return {
    message: {
      token,
      notification: { title, body },
      data: {
        type: 'homework_new',
        homework_id: latest.id,
        child_id: latest.child_id,
        date: latest.date,
        subject: latestSubject,
        merged_count: String(recentCount),
      },
      android: {
        priority: 'HIGH',
        ttl: '86400s',
        collapse_key: collapseKeyOf(latest.child_id, latest.date),
        notification: {
          channel_id: ANDROID_CHANNEL_ID,
          tag,
          sound: 'default',
          proxy: 'ALLOW',
        },
      },
    },
  }
}

/**
 * 家长新建作业成功后调用。
 *
 * 规则：
 * - 未配置 FCM 凭据（且未注入测试 sender）时直接跳过；
 * - 跳过软删行（离线新建又删除后再同步上来）与过去日期的补录行；
 * - 单次批量插入多条时按 `(child_id, date)` 合并，只推该组最新的一条，
 *   配合相同的 Android `tag` 实现连发多科自动覆盖合并成 1 条通知；
 * - 所有错误内部兜住并打日志，绝不影响主流程 HTTP 201 响应。
 */
export async function notifyNewHomeworks(
  rows: Array<Record<string, unknown>>,
  log?: FastifyBaseLogger,
): Promise<void> {
  const creds = loadFcmCredentials()
  const sender = customSender ?? (creds ? defaultSendFcm : null)
  if (!sender) return

  const effectiveCreds: FcmCredentials = creds ?? {
    projectId: 'test-project',
    clientEmail: 'test@example.com',
    privateKey: '',
  }

  const today = todayDateKey()

  // 按 (child_id, date) 归组，每组保留 created_at 最新的一条作为点击落点
  const latestByGroup = new Map<string, HomeworkRowForPush>()
  for (const raw of rows) {
    if (raw['is_deleted'] === true) continue
    const id = typeof raw['id'] === 'string' ? raw['id'] : ''
    const childId = typeof raw['child_id'] === 'string' ? raw['child_id'] : ''
    const familyId = typeof raw['family_id'] === 'string' ? raw['family_id'] : ''
    const date = typeof raw['date'] === 'string' ? raw['date'] : ''
    if (!id || !childId || !familyId || !date) continue
    // 补录过去日期的作业不打扰孩子
    if (date < today) continue

    const item: HomeworkRowForPush = {
      id,
      child_id: childId,
      family_id: familyId,
      date,
      subject: typeof raw['subject'] === 'string' ? raw['subject'] : '',
      content: typeof raw['content'] === 'string' ? raw['content'] : '',
      images: raw['images'],
      attachments: raw['attachments'],
      created_at:
        typeof raw['created_at'] === 'number' || typeof raw['created_at'] === 'string'
          ? raw['created_at']
          : Date.now(),
      is_deleted: false,
    }
    const key = `${familyId}:${childId}:${date}`
    const prev = latestByGroup.get(key)
    if (!prev || Number(item.created_at) >= Number(prev.created_at)) {
      latestByGroup.set(key, item)
    }
  }

  if (latestByGroup.size === 0) return

  for (const latest of latestByGroup.values()) {
    try {
      const tokenRes = await pool.query<{ token: string }>(
        `SELECT token FROM push_tokens WHERE family_id = $1 AND role = 'child' AND child_id = $2`,
        [latest.family_id, latest.child_id],
      )
      if (tokenRes.rows.length === 0) continue

      const anchorMs = Math.min(Date.now(), Number(latest.created_at) || Date.now())
      const sinceMs = anchorMs - MERGE_WINDOW_MS
      const recentRes = await pool.query<{ id: string; subject: string }>(
        `SELECT id, subject
           FROM homework
          WHERE family_id = $1
            AND child_id = $2
            AND date = $3
            AND is_deleted = FALSE
            AND created_at >= $4
          ORDER BY created_at ASC
          LIMIT 20`,
        [latest.family_id, latest.child_id, latest.date, sinceMs],
      )

      const staleTokens: string[] = []
      let okCount = 0
      await Promise.all(
        tokenRes.rows.map(async ({ token }) => {
          const payload = buildHomeworkNotification(
            latest,
            recentRes.rows,
            token,
            today,
          )
          try {
            const outcome = await sender(payload, effectiveCreds)
            if (outcome.ok) {
              okCount += 1
            } else {
              if (outcome.invalidToken) {
                staleTokens.push(token)
              }
              log?.warn(
                {
                  homeworkId: latest.id,
                  childId: latest.child_id,
                  status: outcome.status,
                  invalidToken: outcome.invalidToken ?? false,
                  error: outcome.error,
                },
                'FCM 推送失败',
              )
            }
          } catch (err) {
            log?.warn(
              { err, homeworkId: latest.id, childId: latest.child_id },
              'FCM 推送请求异常',
            )
          }
        }),
      )

      if (okCount > 0) {
        log?.info(
          {
            homeworkId: latest.id,
            childId: latest.child_id,
            subject: latest.subject,
            delivered: okCount,
          },
          '已发送新作业孩子端 FCM 推送',
        )
      }

      if (staleTokens.length > 0) {
        await pool.query('DELETE FROM push_tokens WHERE token = ANY($1::text[])', [
          staleTokens,
        ])
        log?.info({ count: staleTokens.length }, '已清理失效 FCM 令牌')
      }
    } catch (err) {
      log?.warn(
        { err, homeworkId: latest.id, childId: latest.child_id },
        '准备作业推送时出错',
      )
    }
  }
}

/**
 * 孩子端标记作业完成（从 is_done=false 变为 is_done=true）后调用，反向推送通知家长设备。
 *
 * 规则：
 * - 未配置 FCM 凭据（且未注入测试 sender）时直接跳过；
 * - 跳过已删除行；不过滤过去日期（孩子补完昨天的作业同样值得通知家长）；
 * - 同一批次更新多条时按 `(child_id, date)` 合并为最新一条，汇总当日已完成/总条数进度；
 * - 自动清理 FCM 返回的永久失效令牌，绝不阻塞主请求。
 */
export async function notifyHomeworkCompleted(
  rows: Array<Record<string, unknown>>,
  log?: FastifyBaseLogger,
): Promise<void> {
  const creds = loadFcmCredentials()
  const sender = customSender ?? (creds ? defaultSendFcm : null)
  if (!sender) return

  const effectiveCreds: FcmCredentials = creds ?? {
    projectId: 'test-project',
    clientEmail: 'test@example.com',
    privateKey: '',
  }

  const today = todayDateKey()
  const latestByGroup = new Map<string, HomeworkRowForPush>()
  for (const raw of rows) {
    if (raw['is_deleted'] === true || raw['is_done'] !== true) continue
    const id = typeof raw['id'] === 'string' ? raw['id'] : ''
    const childId = typeof raw['child_id'] === 'string' ? raw['child_id'] : ''
    const familyId = typeof raw['family_id'] === 'string' ? raw['family_id'] : ''
    const date = typeof raw['date'] === 'string' ? raw['date'] : ''
    if (!id || !childId || !familyId || !date) continue

    const doneAt =
      typeof raw['done_at'] === 'number' || typeof raw['done_at'] === 'string'
        ? Number(raw['done_at'])
        : Date.now()
    const item: HomeworkRowForPush = {
      id,
      child_id: childId,
      family_id: familyId,
      date,
      subject: typeof raw['subject'] === 'string' ? raw['subject'] : '',
      content: typeof raw['content'] === 'string' ? raw['content'] : '',
      images: raw['images'],
      attachments: raw['attachments'],
      created_at: doneAt,
      is_deleted: false,
    }
    const key = `${familyId}:${childId}:${date}`
    const prev = latestByGroup.get(key)
    if (!prev || Number(item.created_at) >= Number(prev.created_at)) {
      latestByGroup.set(key, item)
    }
  }

  if (latestByGroup.size === 0) return

  for (const latest of latestByGroup.values()) {
    try {
      const tokenRes = await pool.query<{ token: string }>(
        `SELECT token FROM push_tokens WHERE family_id = $1 AND role = 'parent'`,
        [latest.family_id],
      )
      if (tokenRes.rows.length === 0) continue

      const [childRes, statsRes] = await Promise.all([
        pool.query<{ name: string }>(
          `SELECT name FROM children WHERE id = $1 AND family_id = $2 LIMIT 1`,
          [latest.child_id, latest.family_id],
        ),
        pool.query<{ total_count: string; done_count: string }>(
          `SELECT COUNT(*)::text AS total_count,
                  COUNT(*) FILTER (WHERE is_done = TRUE)::text AS done_count
             FROM homework
            WHERE family_id = $1
              AND child_id = $2
              AND date = $3
              AND is_deleted = FALSE`,
          [latest.family_id, latest.child_id, latest.date],
        ),
      ])

      const childName = childRes.rows[0]?.name ?? '孩子'
      const totalCount = Number(statsRes.rows[0]?.total_count ?? 1) || 1
      const doneCount = Number(statsRes.rows[0]?.done_count ?? 1) || 1

      const staleTokens: string[] = []
      let okCount = 0
      await Promise.all(
        tokenRes.rows.map(async ({ token }) => {
          const payload = buildHomeworkDoneNotification(
            latest,
            childName,
            { doneCount, totalCount },
            token,
            today,
          )
          try {
            const outcome = await sender(payload, effectiveCreds)
            if (outcome.ok) {
              okCount += 1
            } else {
              if (outcome.invalidToken) staleTokens.push(token)
              log?.warn(
                {
                  homeworkId: latest.id,
                  childId: latest.child_id,
                  status: outcome.status,
                  invalidToken: outcome.invalidToken ?? false,
                  error: outcome.error,
                },
                '作业完成家长端 FCM 推送失败',
              )
            }
          } catch (err) {
            log?.warn(
              { err, homeworkId: latest.id, childId: latest.child_id },
              '作业完成家长端 FCM 推送异常',
            )
          }
        }),
      )

      if (okCount > 0) {
        log?.info(
          {
            homeworkId: latest.id,
            childId: latest.child_id,
            subject: latest.subject,
            doneCount,
            totalCount,
            delivered: okCount,
          },
          '已发送作业完成家长端 FCM 推送',
        )
      }

      if (staleTokens.length > 0) {
        await pool.query('DELETE FROM push_tokens WHERE token = ANY($1::text[])', [
          staleTokens,
        ])
        log?.info({ count: staleTokens.length }, '已清理失效家长端 FCM 令牌')
      }
    } catch (err) {
      log?.warn(
        { err, homeworkId: latest.id, childId: latest.child_id },
        '准备作业完成推送时出错',
      )
    }
  }
}

/**
 * 扫描并触发所有到点的作业定时提醒（原子认领，防重复推送）。
 *
 * 规则：
 * - 未配置 FCM 凭据（且未注入测试 sender）时直接返回 0，不认领任何行；
 * - 仅针对 `is_deleted = FALSE` 且 `is_done = FALSE` 的未完成作业；
 *   孩子已打勾完成的作业不再打扰；
 * - 超过 24 小时的陈旧提醒不补推；
 * - 使用 `FOR UPDATE SKIP LOCKED` 原子写入 `remind_sent_at`，确保每条定时提醒最多推一次。
 *   家长后续若把 `remind_at` 改成新的未来时间，PATCH 会自动清掉 `remind_sent_at`，即可再次触发。
 *
 * 返回本轮实际认领并处理的作业条数。
 */
export async function dispatchDueHomeworkReminders(
  log?: FastifyBaseLogger,
  nowMs: number = Date.now(),
): Promise<number> {
  const creds = loadFcmCredentials()
  const sender = customSender ?? (creds ? defaultSendFcm : null)
  if (!sender) return 0

  const effectiveCreds: FcmCredentials = creds ?? {
    projectId: 'test-project',
    clientEmail: 'test@example.com',
    privateKey: '',
  }

  const minRemindMs = nowMs - REMINDER_MAX_STALE_MS
  const claimed = await pool.query<HomeworkRowForPush>(
    `UPDATE homework
        SET remind_sent_at = $1
      WHERE id IN (
        SELECT id
          FROM homework
         WHERE remind_at IS NOT NULL
           AND remind_at <= $1
           AND remind_at >= $2
           AND is_deleted = FALSE
           AND is_done = FALSE
           AND (remind_sent_at IS NULL OR remind_sent_at < remind_at)
         ORDER BY remind_at ASC
         LIMIT 50
         FOR UPDATE SKIP LOCKED
      )
      RETURNING id, child_id, family_id, date, subject, content, images, attachments, created_at`,
    [nowMs, minRemindMs],
  )

  if (claimed.rows.length === 0) return 0

  const today = todayDateKey(new Date(nowMs))

  for (const hw of claimed.rows) {
    try {
      const tokenRes = await pool.query<{ token: string }>(
        `SELECT token FROM push_tokens WHERE family_id = $1 AND role = 'child' AND child_id = $2`,
        [hw.family_id, hw.child_id],
      )
      if (tokenRes.rows.length === 0) continue

      const staleTokens: string[] = []
      let okCount = 0
      await Promise.all(
        tokenRes.rows.map(async ({ token }) => {
          const payload = buildHomeworkReminderNotification(hw, token, today)
          try {
            const outcome = await sender(payload, effectiveCreds)
            if (outcome.ok) {
              okCount += 1
            } else {
              if (outcome.invalidToken) staleTokens.push(token)
              log?.warn(
                {
                  homeworkId: hw.id,
                  childId: hw.child_id,
                  status: outcome.status,
                  invalidToken: outcome.invalidToken ?? false,
                  error: outcome.error,
                },
                '作业定时提醒 FCM 推送失败',
              )
            }
          } catch (err) {
            log?.warn(
              { err, homeworkId: hw.id, childId: hw.child_id },
              '作业定时提醒 FCM 推送异常',
            )
          }
        }),
      )

      if (okCount > 0) {
        log?.info(
          {
            homeworkId: hw.id,
            childId: hw.child_id,
            subject: hw.subject,
            delivered: okCount,
          },
          '已触发作业定时提醒推送',
        )
      }

      if (staleTokens.length > 0) {
        await pool.query('DELETE FROM push_tokens WHERE token = ANY($1::text[])', [
          staleTokens,
        ])
        log?.info({ count: staleTokens.length }, '已清理失效 FCM 令牌')
      }
    } catch (err) {
      log?.warn(
        { err, homeworkId: hw.id, childId: hw.child_id },
        '处理作业定时提醒时出错',
      )
    }
  }

  return claimed.rows.length
}

/**
 * 启动后台定时提醒调度循环（默认每 5 秒扫一次索引）。
 * 返回停止函数，供优雅退出时清理定时器。
 */
export function startReminderScheduler(
  log: FastifyBaseLogger,
  intervalMs = 5_000,
): () => void {
  let stopped = false
  let running = false

  const tick = async () => {
    if (stopped || running) return
    running = true
    try {
      await dispatchDueHomeworkReminders(log)
    } catch (err) {
      log.warn({ err }, '作业定时提醒扫描出错')
    } finally {
      running = false
    }
  }

  const kickoff = setTimeout(() => void tick(), 1_000)
  const timer = setInterval(() => void tick(), intervalMs)
  kickoff.unref?.()
  timer.unref?.()

  return () => {
    stopped = true
    clearTimeout(kickoff)
    clearInterval(timer)
  }
}
