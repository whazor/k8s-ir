-- Only probe the assigned Pod IP. Do not let a manifest redirect a probe
-- into the host namespace. A timer is active only while probes exist.
CREATE TEMP TABLE probes(id PRIMARY KEY,cid,live,tcp,slot,address,port,path,tls,timeout,period,
 success_threshold,failure_threshold,due,pending DEFAULT 0,command,pid,cutoff,successes DEFAULT 0,failures DEFAULT 0);
CREATE TEMP TRIGGER probe_begin AFTER UPDATE OF running ON tasks
 WHEN new.running AND NOT old.running BEGIN
 INSERT INTO probes(id,cid,live,tcp,slot,address,port,path,tls,timeout,period,success_threshold,failure_threshold,due,command)
 SELECT uuid_v4(),new.cid,live,json_type(probe,'$.tcpSocket') IS 'object',new.slot,'10.42.0.'||new.slot,
   coalesce((SELECT value->>'$.containerPort' FROM json_each(container,'$.ports')
     WHERE value->>'$.name'=requested),requested),
   coalesce(nullif(probe->>'$.httpGet.path',''),'/'),probe->>'$.httpGet.scheme' IS 'HTTPS',
   max(1,min(60,coalesce(probe->>'$.timeoutSeconds',1))),
   max(1,coalesce(probe->>'$.periodSeconds',10)),max(1,coalesce(probe->>'$.successThreshold',1)),
   max(1,coalesce(probe->>'$.failureThreshold',3)),
   unixepoch('now','subsec')+coalesce(probe->>'$.initialDelaySeconds',0),probe->'$.exec.command'
 FROM (SELECT c.value AS container,f.key='livenessProbe' AS live,f.value AS probe,
          coalesce(f.value->>'$.httpGet.port',f.value->>'$.tcpSocket.port') AS requested
       FROM objects o,json_each(o.doc,'$.spec.containers') c,json_each(c.value) f
       WHERE o.resource='pods' AND o.doc->>'$.metadata.uid'=new.uid AND c.key=new.idx
         AND f.key IN ('readinessProbe','livenessProbe') AND f.type='object')
 WHERE new.slot IS NOT NULL AND (json_type(probe,'$.exec.command')='array'
   OR (json_type(probe,'$.tcpSocket')='object' AND coalesce(probe->>'$.tcpSocket.host','')='')
   OR (json_type(probe,'$.httpGet')='object' AND coalesce(probe->>'$.httpGet.scheme','HTTP') IN ('HTTP','HTTPS')
        AND coalesce(probe->>'$.httpGet.host','')=''));
END;
CREATE TEMP TRIGGER probe_wake AFTER INSERT ON probes WHEN (SELECT count(*) FROM probes)=1 BEGIN
 SELECT toggle_probes(1);
END;
CREATE TEMP TRIGGER probe_done AFTER UPDATE OF successes,failures ON probes WHEN NOT new.live BEGIN
 UPDATE tasks SET passed=(new.successes>=new.success_threshold)
 WHERE cid=new.cid AND exit_code IS NULL AND running AND
  ((passed=0 AND new.successes>=new.success_threshold) OR (passed=1 AND new.failures>=new.failure_threshold));
END;
-- Report the first failure even when the Pod has never been Ready. Keep one
-- Event per Pod UID and container across retries, recoveries and restarts.
CREATE TEMP TRIGGER readiness_warning AFTER UPDATE OF failures ON probes
 WHEN NOT new.live AND new.failures>0 BEGIN
 UPDATE revision SET rv=rv+1;
 INSERT INTO objects
 SELECT 'events',p.ns,t.uid||'.readiness.'||t.idx,json_object(
   'apiVersion','v1','kind','Event','metadata',json_object(
     'namespace',p.ns,'name',t.uid||'.readiness.'||t.idx,'uid',uuid_v4(),
     'resourceVersion',cast(rv AS TEXT),'creationTimestamp',strftime('%FT%TZ','now')),
   'involvedObject',json_object('apiVersion','v1','kind','Pod','namespace',p.ns,
     'name',p.name,'uid',t.uid,'fieldPath','spec.containers{'||t.container_name||'}'),
   'type','Warning','reason','Unhealthy','action','ReadinessProbe',
   'source',json_object('component','kubelet','host','local'),
   'reportingComponent','kubelet','reportingInstance','local',
   'firstTimestamp',strftime('%FT%TZ','now'),'lastTimestamp',strftime('%FT%TZ','now'),
   'eventTime',strftime('%FT%H:%M:%f000Z','now'),'count',1,
   'message','Readiness probe failed for container '||t.container_name||': '||
     CASE WHEN new.command IS NOT NULL THEN 'exec'
          WHEN typeof(new.port)='text' THEN 'unknown port '||new.port
          WHEN new.tcp THEN 'TCP '||new.address||':'||new.port
          ELSE iif(new.tls,'HTTPS','HTTP')||' GET '||new.address||':'||new.port||
            substr(new.path,1,instr(new.path||'?','?')-1) END)
 FROM tasks t JOIN objects p ON p.resource='pods' AND p.doc->>'$.metadata.uid'=t.uid,revision
 WHERE t.cid=new.cid AND t.running AND t.exit_code IS NULL
 ON CONFLICT(resource,ns,name) DO UPDATE SET doc=json_set(objects.doc,
   '$.metadata.resourceVersion',excluded.doc->>'$.metadata.resourceVersion',
   '$.lastTimestamp',excluded.doc->>'$.lastTimestamp',
   '$.count',min(2147483647,(objects.doc->>'$.count')+1));
END;
CREATE TEMP TABLE stop_deadlines(cid PRIMARY KEY,due);
CREATE TEMP TRIGGER cancel_force AFTER UPDATE OF exit_code ON tasks WHEN new.exit_code IS NOT NULL BEGIN
 DELETE FROM stop_deadlines WHERE cid=new.cid;
END;
CREATE TEMP TRIGGER probe_unhealthy AFTER UPDATE OF failures ON probes
 WHEN new.live AND new.failures>=new.failure_threshold BEGIN
 INSERT OR REPLACE INTO stop_deadlines
 SELECT t.cid,unixepoch('now','subsec')+max(0,coalesce(c.value->>'$.livenessProbe.terminationGracePeriodSeconds',
    p.doc->>'$.spec.terminationGracePeriodSeconds',30))
 FROM tasks t JOIN objects p ON p.resource='pods' AND p.doc->>'$.metadata.uid'=t.uid
 JOIN json_each(p.doc,'$.spec.containers') c ON c.key=t.idx WHERE t.cid=new.cid AND t.exit_code IS NULL;
 SELECT arm_deadline(delay) FROM next_deadline;
 SELECT stop(pid) FROM tasks WHERE cid=new.cid AND exit_code IS NULL AND running;
 DELETE FROM probes WHERE cid=new.cid;
END;
CREATE TEMP TRIGGER probe_stop AFTER UPDATE OF exit_code ON tasks WHEN new.exit_code IS NOT NULL BEGIN
 DELETE FROM probes WHERE cid=new.cid;
END;
CREATE TEMP TRIGGER probe_delete AFTER DELETE ON tasks BEGIN
 DELETE FROM probes WHERE cid=old.cid;
END;
CREATE TEMP TRIGGER cancel_exec_probe AFTER DELETE ON probes WHEN old.pid>1 BEGIN
 SELECT stop(old.pid);
END;
CREATE TEMP TRIGGER probe_idle AFTER DELETE ON probes WHEN NOT EXISTS(SELECT 1 FROM probes) AND NOT EXISTS(SELECT 1 FROM hook_requests) BEGIN
 SELECT toggle_probes(0);
END;
