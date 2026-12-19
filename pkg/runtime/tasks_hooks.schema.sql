-- Each asynchronous action gets a new ID, independent of the container
-- and its probes. A late reply cannot affect a replacement container.
CREATE TEMP TABLE lifecycle(cid PRIMARY KEY,container,grace);
CREATE TEMP TABLE hook_requests(id PRIMARY KEY,cid,stopping,action,grace,due,pid,passed);
CREATE TEMP VIEW hook_http AS
 SELECT h.id,coalesce(nullif(action->>'$.httpGet.host',''),'10.42.0.'||slot) AS address,
   coalesce((SELECT value->>'$.containerPort' FROM json_each(container,'$.ports')
     WHERE value->>'$.name'=action->>'$.httpGet.port'),action->>'$.httpGet.port') AS port,
   coalesce(nullif(action->>'$.httpGet.path',''),'/') AS path,
   action->>'$.httpGet.scheme' IS 'HTTPS' AS tls
 FROM hook_requests h JOIN lifecycle USING(cid) JOIN tasks USING(cid)
 WHERE json_type(action,'$.httpGet')='object' AND coalesce(action->>'$.httpGet.scheme','HTTP') IN('HTTP','HTTPS');

CREATE TEMP TRIGGER hook_start AFTER UPDATE OF running ON tasks
 WHEN new.running AND NOT old.running AND NOT new.post_done BEGIN
 INSERT INTO hook_requests(id,cid,stopping,action,grace)
 SELECT uuid_v4(),cid,0,container->'$.lifecycle.postStart',max(1,grace) FROM lifecycle WHERE cid=new.cid;
END;
CREATE TEMP TRIGGER hook_launch AFTER INSERT ON hook_requests BEGIN
 SELECT toggle_probes(1) WHERE (SELECT count(*) FROM hook_requests)=1 AND NOT EXISTS(SELECT 1 FROM probes);
 -- HTTP actions may reach an assigned local Pod address only.
 UPDATE hook_requests SET due=unixepoch('now','subsec')+new.grace,
   pid=CASE WHEN json_type(new.action,'$.exec.command')='array'
         THEN exec_hook(new.cid,new.action->'$.exec.command')
       WHEN EXISTS(SELECT 1 FROM hook_http h WHERE h.id=new.id
         AND typeof(port)='integer' AND port BETWEEN 1 AND 65535
         AND path LIKE '/%' AND path NOT GLOB '*[^a-zA-Z0-9/_.?&=%~-]*'
         AND address IN (SELECT '10.42.0.'||slot FROM tasks WHERE running AND exit_code IS NULL)
         AND http_probe(h.id,address,port,path,max(1,min(60,new.grace)),tls))
         THEN 0 ELSE -1 END WHERE id=new.id;
 UPDATE hook_requests SET passed=0 WHERE id=new.id AND pid<0;
END;
CREATE TEMP TRIGGER hook_complete AFTER UPDATE OF passed ON hook_requests BEGIN
 SELECT stop(pid) FROM tasks WHERE cid=new.cid AND exit_code IS NULL AND (new.stopping OR NOT new.passed);
 UPDATE tasks SET post_done=1 WHERE cid=new.cid AND exit_code IS NULL AND NOT new.stopping AND new.passed;
 DELETE FROM hook_requests WHERE id=new.id;
END;
CREATE TEMP TRIGGER hook_idle AFTER DELETE ON hook_requests
 WHEN NOT EXISTS(SELECT 1 FROM probes) AND NOT EXISTS(SELECT 1 FROM hook_requests) BEGIN
 SELECT toggle_probes(0);
END;
CREATE TEMP TRIGGER hook_cleanup AFTER DELETE ON tasks BEGIN
 SELECT stop(pid) FROM hook_requests WHERE cid=old.cid AND pid>1;
 DELETE FROM hook_requests WHERE cid=old.cid;
 DELETE FROM lifecycle WHERE cid=old.cid;
 DELETE FROM volumes WHERE uid=old.cid;
 DELETE FROM empty_dirs WHERE uid=old.uid AND NOT EXISTS(SELECT 1 FROM tasks WHERE uid=old.uid);
END;

CREATE TEMP VIEW child_exit AS SELECT exit_code AS code,pid FROM tasks WHERE false;
CREATE TEMP TRIGGER record_exit INSTEAD OF INSERT ON child_exit BEGIN
 UPDATE hook_requests SET passed=new.code=0 WHERE pid=new.pid;
 UPDATE probes SET pid=NULL,pending=0,successes=iif(new.code=0,successes+1,0),
   failures=iif(new.code=0,0,failures+1) WHERE pid=new.pid;
 INSERT INTO restart_queue(cid,due,code)
 SELECT t.cid,unixepoch('now','subsec')+min(300,10 << min(5,t.restarts)),new.code
 FROM tasks t JOIN objects p ON p.resource='pods' AND p.doc->>'$.metadata.uid'=t.uid
 WHERE t.pid=new.pid AND t.exit_code IS NULL AND NOT t.expired AND t.ref IN(SELECT reference FROM images)
   AND p.doc->>'$.metadata.deletionTimestamp' IS NULL AND (t.idx<0 OR json_array_length(p.doc,'$.spec.containers')=1)
   AND (t.idx>=0 OR new.code<>0)
   AND (coalesce(p.doc->>'$.spec.restartPolicy','Always')='Always' OR (new.code<>0 AND p.doc->>'$.spec.restartPolicy'='OnFailure'))
   AND NOT EXISTS(SELECT 1 FROM owned a JOIN parents j ON j.uid=a.parent
      WHERE a.child=t.uid AND j.resource='jobs' AND t.restarts>=coalesce(j.doc->>'$.spec.backoffLimit',6));
 UPDATE tasks SET exit_code=new.code,finished_at=strftime('%FT%TZ','now') WHERE pid=new.pid AND exit_code IS NULL;
 INSERT INTO sandbox(uid,slot)
 SELECT t.uid,t.slot FROM tasks t JOIN objects p ON p.resource='pods' AND p.doc->>'$.metadata.uid'=t.uid
 WHERE t.pid=new.pid AND t.idx<0 AND t.exit_code=0 AND NOT t.expired AND p.doc->>'$.metadata.deletionTimestamp' IS NULL;
 SELECT start_group(uid,1) FROM sandbox;
 DELETE FROM sandbox;
END;
CREATE TEMP VIEW http_result AS SELECT id,passed FROM hook_requests WHERE false;
CREATE TEMP TRIGGER record_http INSTEAD OF INSERT ON http_result BEGIN
 UPDATE hook_requests SET passed=new.passed WHERE id=new.id;
 UPDATE probes SET successes=iif(new.passed,successes+1,0),failures=iif(new.passed,0,failures+1),pending=0
 WHERE id=new.id;
END;
