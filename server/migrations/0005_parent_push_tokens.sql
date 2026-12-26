-- 扩展 push_tokens 支持家长端设备登记，实现孩子完成作业后反向推送通知家长。
--
-- 既有记录全部为孩子端令牌，role 默认回填为 'child'；
-- 家长端登记时 role = 'parent'、child_id = NULL（一台家长设备接收全家所有孩子的完成通知）。

ALTER TABLE push_tokens
  ADD COLUMN IF NOT EXISTS role TEXT NOT NULL DEFAULT 'child';

ALTER TABLE push_tokens
  ALTER COLUMN child_id DROP NOT NULL;

CREATE INDEX IF NOT EXISTS idx_push_tokens_family_role
  ON push_tokens (family_id, role);
