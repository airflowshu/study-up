/** 日期工具。全部按**本地时区**算，不用 toISOString ——
 *  那个会转成 UTC，晚上 8 点之后「今天」就变成明天了。 */

const pad = (n: number) => (n < 10 ? `0${n}` : `${n}`)

/** yyyy-MM-dd */
export function toDateStr(d: Date): string {
  return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}`
}

export function todayStr(): string {
  return toDateStr(new Date())
}

/** 解析 yyyy-MM-dd 为本地零点的 Date */
export function parseDateStr(s: string): Date {
  const [y, m, d] = s.split('-').map(Number)
  return new Date(y ?? 1970, (m ?? 1) - 1, d ?? 1)
}

export function addDays(s: string, n: number): string {
  const d = parseDateStr(s)
  d.setDate(d.getDate() + n)
  return toDateStr(d)
}

const WEEKDAYS = ['周日', '周一', '周二', '周三', '周四', '周五', '周六']

export function weekday(s: string): string {
  return WEEKDAYS[parseDateStr(s).getDay()] ?? ''
}

/** 「今天」「昨天」「明天」，其余给「3月5日」式短日期 */
export function friendlyDate(s: string): string {
  const today = todayStr()
  if (s === today) return '今天'
  if (s === addDays(today, -1)) return '昨天'
  if (s === addDays(today, 1)) return '明天'
  const d = parseDateStr(s)
  return `${d.getMonth() + 1}月${d.getDate()}日`
}

/** 「2026年11月2日 周一」 */
export function fullDate(s: string): string {
  const d = parseDateStr(s)
  return `${d.getFullYear()}年${d.getMonth() + 1}月${d.getDate()}日 ${weekday(s)}`
}

/** 毫秒时间戳 → HH:mm */
export function timeOf(ms: number): string {
  const d = new Date(ms)
  return `${pad(d.getHours())}:${pad(d.getMinutes())}`
}

/** 毫秒时间戳 → yyyy-MM-dd HH:mm:ss（分钟对齐的定时提醒即 yyyy-MM-dd HH:mm:00） */
export function formatDateTimeSeconds(ms: number): string {
  const d = new Date(ms)
  return `${toDateStr(d)} ${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`
}

/** 解析定时提醒表单的日期（yyyy-MM-dd）与时间（HH:mm），秒数固定为 00，返回本地时区对应的毫秒时间戳。 */
export function parseRemindDateTime(dateStr: string, timeStr: string): number | null {
  const dm = /^(\d{4})-(\d{2})-(\d{2})$/.exec(dateStr.trim())
  const tm = /^(\d{2}):(\d{2})(?::\d{2})?$/.exec(timeStr.trim())
  if (!dm || !tm) return null
  const y = Number(dm[1])
  const mo = Number(dm[2])
  const d = Number(dm[3])
  const h = Number(tm[1])
  const mi = Number(tm[2])
  if (mo < 1 || mo > 12 || d < 1 || d > 31 || h > 23 || mi > 59) return null
  const dt = new Date(y, mo - 1, d, h, mi, 0, 0)
  if (
    dt.getFullYear() !== y ||
    dt.getMonth() !== mo - 1 ||
    dt.getDate() !== d
  ) {
    return null
  }
  return dt.getTime()
}

/** 把毫秒时间戳拆回 `<input type="date">` 与 `<input type="time">` 需要的字符串。 */
export function splitRemindMs(ms: number): { date: string; time: string } {
  const d = new Date(ms)
  return {
    date: toDateStr(d),
    time: `${pad(d.getHours())}:${pad(d.getMinutes())}`,
  }
}

/** 列表卡片用的紧凑提醒时间：「今天 19:30」「明天 08:00」「12-08 19:30」。 */
export function formatShortRemindTime(ms: number): string {
  const d = new Date(ms)
  const ds = toDateStr(d)
  const hm = `${pad(d.getHours())}:${pad(d.getMinutes())}`
  const today = todayStr()
  if (ds === today) return `今天 ${hm}`
  if (ds === addDays(today, 1)) return `明天 ${hm}`
  return `${pad(d.getMonth() + 1)}-${pad(d.getDate())} ${hm}`
}

/** 开启定时提醒时的默认推荐时间（始终落在未来且秒数为 :00）。 */
export function defaultRemindSlot(homeworkDate: string): { date: string; time: string } {
  const now = new Date()
  const today = todayStr()
  if (homeworkDate > today) {
    return { date: homeworkDate, time: '19:30' }
  }
  const tonight = parseRemindDateTime(today, '19:30')
  if (homeworkDate === today && tonight !== null && tonight > now.getTime() + 15 * 60_000) {
    return { date: today, time: '19:30' }
  }
  const plus30 = new Date(Math.ceil((now.getTime() + 30 * 60_000) / (5 * 60_000)) * (5 * 60_000))
  return splitRemindMs(plus30.getTime())
}

/** 相对时间：刚刚 / 5 分钟前 / 3 小时前 / 2 天前 / 3月5日 */
export function timeAgo(ms: number): string {
  const diff = Date.now() - ms
  if (diff < 60_000) return '刚刚'
  if (diff < 3_600_000) return `${Math.floor(diff / 60_000)} 分钟前`
  if (diff < 86_400_000) return `${Math.floor(diff / 3_600_000)} 小时前`
  if (diff < 7 * 86_400_000) return `${Math.floor(diff / 86_400_000)} 天前`
  return fullDate(toDateStr(new Date(ms))).split(' ')[0] ?? ''
}
