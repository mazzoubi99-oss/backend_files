BEGIN;
CREATE TABLE IF NOT EXISTS task_queue (
    id BIGINT PRIMARY KEY,
    actiontype TEXT NOT NULL,
    collection TEXT NOT NULL,
    doc_id TEXT NOT NULL,
    data JSONB,
    old_data JSONB,
    createdat TIMESTAMP NOT NULL,
    issynced BOOLEAN DEFAULT FALSE,
    m_id TEXT,
    p_id TEXT,
    user_id TEXT,
    ip_address INET
);
ALTER TABLE task_queue ADD COLUMN IF NOT EXISTS old_data JSONB;
CREATE INDEX IF NOT EXISTS idx_task_queue_old_data ON task_queue USING GIN (old_data);
CREATE INDEX IF NOT EXISTS idx_task_queue_branch_cursor ON task_queue (m_id, p_id, id);
COMMIT;
