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
/** 同一孩子同一天连发多科时的标题汇总窗口（15 分钟）。 */
const MERGE_WINDOW_MS = 15 * 60 * 1000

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
      type: 'homework_new'
      homework_id: string
      child_id: string
      date: string
      subject: string
      merged_count: string
    }
    android: {
      priority: 'HIGH'
      ttl: string
      collapse_key: string
      notification: {
        channel_id: string
        tag: string
        sound: string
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
        `SELECT token FROM push_tokens WHERE family_id = $1 AND child_id = $2`,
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
            if (!outcome.ok) {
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
