-- 分组内每用户并发上限（0 = 不限制）。
-- 并发槽位由 Redis 原子维护，维度是 user_id + group_id；API Key 不参与限流维度。
ALTER TABLE groups ADD COLUMN IF NOT EXISTS max_concurrency integer NOT NULL DEFAULT 0;

COMMENT ON COLUMN groups.max_concurrency IS
    '分组内每用户并发上限；0 表示不限制；与 users.concurrency 全局上限同时生效。';
