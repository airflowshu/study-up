/**
 * 孩子端设备推送令牌登记与注销。
 *
 * 强制要求 `role === 'child'`：
 * 家长手机上点「一键预览孩子端」时云端令牌仍是家长身份，
 * 由服务端挡住，绝不会把家长手机误登记成接收新作业推送的设备。
 */
import type { FastifyInstance, FastifyRequest } from 'fastify'
import { requireAuth } from '../auth/guard.js'
import { badRequest, forbidden, unauthorized } from '../errors.js'
import { pool } from '../db/pool.js'
import { isFcmConfigured } from '../push/fcm.js'

const VALID_PLATFORMS = new Set(['android', 'ios'])

function deviceIdOf(req: FastifyRequest): string | null {
  const raw = req.headers['x-device-id']
  return typeof raw === 'string' && raw.trim().length > 0
    ? raw.trim().slice(0, 64)
    : null
}

function normalizeToken(raw: unknown): string {
  const token = typeof raw === 'string' ? raw.trim() : ''
  if (!token || token.length > 4096) {
    throw badRequest('缺少合法的推送令牌')
  }
  return token
}

export async function pushRoutes(app: FastifyInstance): Promise<void> {
  // ---- 登记 / 刷新当前孩子设备的 FCM 令牌 ----
  app.put(
    '/v1/push/token',
    { preHandler: requireAuth },
    async (req, reply) => {
      const auth = req.auth
      if (!auth) throw unauthorized()
      if (auth.role !== 'child' || !auth.childId) {
        throw forbidden('仅孩子端登录态可以登记推送令牌')
      }

      const body = (req.body ?? {}) as { token?: unknown; platform?: unknown }
      const token = normalizeToken(body.token)
      const rawPlatform =
        typeof body.platform === 'string' ? body.platform.trim().toLowerCase() : 'android'
      const platform = VALID_PLATFORMS.has(rawPlatform) ? rawPlatform : 'android'
      const dev = deviceIdOf(req)
      const now = Date.now()

      await pool.query(
        `INSERT INTO push_tokens (token, family_id, child_id, device_id, platform, created_at, updated_at)
         VALUES ($1, $2, $3, $4, $5, $6, $6)
         ON CONFLICT (token) DO UPDATE
           SET family_id  = EXCLUDED.family_id,
               child_id   = EXCLUDED.child_id,
               device_id  = EXCLUDED.device_id,
               platform   = EXCLUDED.platform,
               updated_at = EXCLUDED.updated_at`,
        [token, auth.familyId, auth.childId, dev, platform, now],
      )

      // 同一台设备轮换了新 FCM token：清掉该设备残留的旧 token，避免同一台平板连收两份
      if (dev) {
        await pool.query(
          `DELETE FROM push_tokens WHERE device_id = $1 AND token <> $2`,
          [dev, token],
        )
      }

      return reply.code(200).send({ ok: true, enabled: isFcmConfigured() })
    },
  )

  // ---- 注销推送令牌（孩子退出登录时调用） ----
  app.delete(
    '/v1/push/token',
    { preHandler: requireAuth },
    async (req, reply) => {
      const auth = req.auth
      if (!auth) throw unauthorized()

      const body = (req.body ?? {}) as { token?: unknown }
      const token = typeof body.token === 'string' ? body.token.trim() : ''
      const dev = deviceIdOf(req)

      if (token) {
        await pool.query(
          `DELETE FROM push_tokens WHERE token = $1 AND family_id = $2`,
          [token, auth.familyId],
        )
      } else if (dev) {
        await pool.query(
          `DELETE FROM push_tokens WHERE device_id = $1 AND family_id = $2`,
          [dev, auth.familyId],
        )
      }

      return reply.code(204).send()
    },
  )
}
