BEGIN;
SELECT force_stop(cid) FROM stop_deadlines WHERE due<=unixepoch('now','subsec') AND
  cid IN(SELECT cid FROM tasks WHERE exit_code IS NULL AND pid>1);
DELETE FROM stop_deadlines WHERE due<=unixepoch('now','subsec');
UPDATE tasks SET expired=1 WHERE exit_code IS NULL AND uid IN
 (SELECT uid FROM deadlines WHERE due<=unixepoch('subsec'));
SELECT stop(pid) FROM tasks WHERE expired AND pid>0 AND exit_code IS NULL;
DELETE FROM deadlines WHERE due<=unixepoch('subsec');
UPDATE tasks SET exit_code=137,finished_at=strftime('%FT%TZ','now') WHERE expired AND cid IN (SELECT cid FROM restart_queue);
DELETE FROM restart_queue WHERE cid IN(SELECT cid FROM tasks WHERE expired);
UPDATE restart_queue SET ready=1 WHERE due<=unixepoch('now','subsec');
UPDATE job_retries SET ready=1 WHERE due<=unixepoch('now','subsec');
SELECT arm_deadline(delay) FROM next_deadline;
COMMIT;
