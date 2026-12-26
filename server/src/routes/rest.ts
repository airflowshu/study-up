/**
 * 数据通道：`/v1/rdb/rest/:table`。
 *
 * 这是与老客户端兼容的关键一层。路由形态、查询语法、状态码、Prefer 语义
 * 全部按 PostgREST 的习惯来，客户端的数据层因此零改动。
 */
import type { FastifyInstance, FastifyReply, FastifyRequest } from 'fastify'
import { conflict, unauthorized } from '../errors.js'
import { attachAuth, requireAuth } from '../auth/guard.js'
import { pool } from '../db/pool.js'
import { notifyHomeworkCompleted, notifyNewHomeworks } from '../push/fcm.js'
import {
  buildDelete,
  buildInsert,
  buildSelect,
  buildUpdate,
  readableColumns,
  requireTable,
} from '../rest/build.js'
import { parseQuery } from '../rest/parse.js'
import type { TableDef } from '../rest/tables.js'

function rawQuery(req: FastifyRequest): string {
  const url = req.raw.url ?? ''
  const at = url.indexOf('?')
  return at < 0 ? '' : url.slice(at + 1)
}

function wantsRepresentation(req: FastifyRequest): boolean {
  const prefer = String(req.headers['prefer'] ?? '')
  return prefer.includes('return=representation')
}

/** PG 唯一键冲突（23505）映射成 409，客户端据此走"已存在"分支。 */
function mapPgError(e: unknown): never {
  const err = e as { code?: string; constraint?: string; message?: string }
  if (err.code === '23505') {
    throw conflict('记录已存在')
  }
  if (err.code === '23503') {
    throw conflict('关联的数据不存在')
  }
  if (err.code === '22P02') {
    throw conflict('字段类型不对')
  }
  throw e
}

function tableOf(req: FastifyRequest): TableDef {
  const params = req.params as { table?: string }
  return requireTable(String(params.table ?? ''))
}

export async function restRoutes(app: FastifyInstance): Promise<void> {
  app.get(
    '/v1/rdb/rest/:table',
    async (req: FastifyRequest, reply: FastifyReply) => {
      await attachAuth(req)
      const table = tableOf(req)

      // 没登录且该表不允许匿名读 → 401（不是 403）：
      // 客户端的 401 分支会清 token 重新登录，403 则会被当成业务错误弹给用户。
      if (!req.auth && !table.read.anon) throw unauthorized()

      const query = parseQuery(rawQuery(req), table)
      const built = buildSelect(table, query, req.auth)

      try {
        const res = await pool.query(built.text, built.values)
        return reply.send(res.rows)
      } catch (e) {
        mapPgError(e)
      }
    },
  )

  app.post(
    '/v1/rdb/rest/:table',
    { preHandler: requireAuth },
    async (req: FastifyRequest, reply: FastifyReply) => {
      const table = tableOf(req)
      const auth = req.auth
      if (!auth) throw unauthorized()

      // 客户端 insert 传的是单元素数组，这里也容忍单对象
      const body = req.body as unknown
      const rows = Array.isArray(body)
        ? (body as Array<Record<string, unknown>>)
        : [body as Record<string, unknown>]

      const built = buildInsert(table, rows, auth)

      try {
        const res = await pool.query(built.text, built.values)
        // 家长新建作业后异步推送给对应孩子的设备，绝不阻塞保存响应
        if (table.name === 'homework' && auth.role === 'parent' && res.rows.length > 0) {
          void notifyNewHomeworks(res.rows as Array<Record<string, unknown>>, req.log)
        }
        if (!wantsRepresentation(req)) {
          return reply.code(201).send()
        }
        return reply.code(201).send(res.rows)
      } catch (e) {
        mapPgError(e)
      }
    },
  )

  app.patch(
    '/v1/rdb/rest/:table',
    { preHandler: requireAuth },
    async (req: FastifyRequest, reply: FastifyReply) => {
      const table = tableOf(req)
      const auth = req.auth
      if (!auth) throw unauthorized()

      const query = parseQuery(rawQuery(req), table)
      const patch = (req.body ?? {}) as Record<string, unknown>
      const built = buildUpdate(table, query, patch, auth)

      try {
        // 孩子把作业标成已完成前，先查出哪些匹配行原本是未完成，避免重复重试 PATCH 造成重复推送
        let previouslyUndoneIds: Set<string> | null = null
        if (
          table.name === 'homework' &&
          auth.role === 'child' &&
          patch['is_done'] === true
        ) {
          const probe = buildSelect(
            table,
            {
              ...query,
              select: ['id', 'is_done', 'is_deleted'],
              order: [],
              limit: 500,
            },
            auth,
          )
          const preRes = await pool.query<{
            id: string
            is_done: boolean
            is_deleted: boolean
          }>(probe.text, probe.values)
          previouslyUndoneIds = new Set(
            preRes.rows
              .filter((r) => !r.is_done && !r.is_deleted)
              .map((r) => r.id),
          )
        }

        const res = await pool.query(built.text, built.values)

        // 孩子新打勾完成作业：异步推送 FCM 通知家长设备，不阻塞打勾响应
        if (
          previouslyUndoneIds &&
          previouslyUndoneIds.size > 0 &&
          res.rows.length > 0
        ) {
          const newlyCompleted = (res.rows as Array<Record<string, unknown>>).filter(
            (r) =>
              typeof r['id'] === 'string' &&
              previouslyUndoneIds!.has(r['id'] as string) &&
              r['is_done'] === true &&
              r['is_deleted'] !== true,
          )
          if (newlyCompleted.length > 0) {
            void notifyHomeworkCompleted(newlyCompleted, req.log)
          }
        }

        // 家长软删孩子时顺手清掉他名下设备的推送令牌，避免孤儿令牌残留
        if (
          table.name === 'children' &&
          auth.role === 'parent' &&
          patch['is_deleted'] === true &&
          res.rows.length > 0
        ) {
          const ids = (res.rows as Array<{ id?: unknown }>)
            .map((r) => (typeof r.id === 'string' ? r.id : ''))
            .filter(Boolean)
          if (ids.length > 0) {
            void pool
              .query(
                "DELETE FROM push_tokens WHERE family_id = $1 AND role = 'child' AND child_id = ANY($2::text[])",
                [auth.familyId, ids],
              )
              .catch(() => {})
          }
        }
        // 匹配 0 行也是 200 + []，绝不能 404：
        // 客户端靠这个判断"云端还没有这行"，进而补一次 insert。
        return reply.send(wantsRepresentation(req) ? res.rows : res.rows)
      } catch (e) {
        mapPgError(e)
      }
    },
  )

  app.delete(
    '/v1/rdb/rest/:table',
    { preHandler: requireAuth },
    async (req: FastifyRequest, reply: FastifyReply) => {
      const table = tableOf(req)
      const auth = req.auth
      if (!auth) throw unauthorized()

      const query = parseQuery(rawQuery(req), table)
      const built = buildDelete(table, query, auth)

      const res = await pool.query(built.text, built.values)
      return reply.code(200).send(res.rows)
    },
  )

  // 让「该表能不能读」的判断在启动期就被用到，避免 cfg 里写错列名到运行时才发现
  void readableColumns
}
