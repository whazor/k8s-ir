BEGIN;
UPDATE tasks SET running=1,started_at=strftime('%FT%TZ','now') WHERE running=0 AND pid>0 AND exit_code IS NULL AND started(cid);
COMMIT;
