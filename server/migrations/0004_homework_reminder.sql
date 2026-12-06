-- 作业定时二次推送提醒。
--
-- 家长在布置或编辑作业时可选填具体提醒时间（yyyy-MM-dd HH:mm:00，库内统一存毫秒时间戳），
-- 到点后服务端定时任务会对尚未完成且未删除的作业再次触发一次 FCM 推送。
--
-- 两列职责分离：
--   - remind_at      ：家长设置的提醒时刻（NULL 表示未开启）；
--   - remind_sent_at ：服务端实际触发推送的时刻（只由服务端维护，客户端只读不可写）。
-- 家长修改 remind_at 为新时间时，服务端会自动把 remind_sent_at 置空，从而支持重新定时。

ALTER TABLE homework
  ADD COLUMN IF NOT EXISTS remind_at BIGINT,
  ADD COLUMN IF NOT EXISTS remind_sent_at BIGINT;

-- 仅覆盖「设了提醒且未完成、未删除」的少量活跃行，调度轮询走索引几乎零开销。
CREATE INDEX IF NOT EXISTS idx_homework_pending_remind
  ON homework (remind_at)
  WHERE remind_at IS NOT NULL AND is_deleted = FALSE AND is_done = FALSE;
