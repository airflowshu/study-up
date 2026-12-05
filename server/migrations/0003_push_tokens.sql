-- 孩子端设备推送令牌（FCM）。
--
-- 主键用 token 本身：同一台设备换孩子登录或重装后 UPSERT 直接覆盖归属，
-- 避免把 A 孩子的作业错推到已改登 B 孩子的设备上。
-- 服务端下发收到 UNREGISTERED / 无效令牌错误时会自动清理死记录。

CREATE TABLE IF NOT EXISTS push_tokens (
  token      TEXT PRIMARY KEY,
  family_id  TEXT NOT NULL,
  child_id   TEXT NOT NULL,
  device_id  TEXT,
  platform   TEXT NOT NULL DEFAULT 'android',
  created_at BIGINT NOT NULL,
  updated_at BIGINT NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_push_tokens_child
  ON push_tokens (family_id, child_id);

CREATE INDEX IF NOT EXISTS idx_push_tokens_device
  ON push_tokens (device_id)
  WHERE device_id IS NOT NULL;
