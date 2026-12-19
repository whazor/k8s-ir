-- Restrict local restarts to single-container OCI Pods until the shared
-- network namespace can be held across individual sibling restarts.
CREATE TEMP TABLE restart_queue(cid PRIMARY KEY,due,code,ready DEFAULT 0);
CREATE TEMP TRIGGER restart_wait AFTER INSERT ON restart_queue BEGIN
 SELECT remove_pid(new.cid);
 DELETE FROM probes WHERE cid=new.cid;
 DELETE FROM hook_requests WHERE cid=new.cid;
 UPDATE tasks SET pid=0,running=0,last_state=json_object('terminated',json_object(
   'exitCode',new.code,'reason',iif(new.code=0,'Completed','Error'),'startedAt',started_at,
   'finishedAt',strftime('%FT%TZ','now'),'containerID','crun://'||cid))
 WHERE cid=new.cid;
 SELECT arm_deadline(delay) FROM next_deadline;
END;
CREATE TEMP TRIGGER restart_drop AFTER DELETE ON tasks BEGIN
 DELETE FROM restart_queue WHERE cid=old.cid;
END;
CREATE TEMP TRIGGER restart_due AFTER UPDATE OF ready ON restart_queue WHEN new.ready BEGIN
 DELETE FROM restart_queue WHERE cid=new.cid;
 INSERT INTO sandbox(uid,slot) SELECT uid,slot FROM tasks WHERE cid=new.cid AND NOT expired;
 DELETE FROM volumes WHERE uid=new.cid;
 DELETE FROM lifecycle WHERE cid=new.cid;
 SELECT close_fd(fd) FROM pod_logs WHERE uid=new.cid AND fd>2;
 DELETE FROM pod_logs WHERE uid=new.cid;
 UPDATE tasks SET cid=uuid_v4(),pid=NULL,running=0,restarts=restarts+1,started_at=NULL,post_done=1,
   passed=idx<0 OR (SELECT json_type(doc,'$.spec.containers[0].readinessProbe') IS NULL FROM objects
     WHERE resource='pods' AND doc->>'$.metadata.uid'=tasks.uid)
 WHERE cid=new.cid AND NOT expired;
 SELECT start_group(uid,1) FROM sandbox;
 DELETE FROM sandbox;
END;
