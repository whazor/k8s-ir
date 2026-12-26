-- One child and one log per container. All siblings own the same Pod IP.
CREATE TEMP TABLE tasks(uid,idx,cid PRIMARY KEY,container_name,ref,pid,exit_code,slot,running DEFAULT 0,post_done DEFAULT 1,passed DEFAULT 1,started_at,finished_at,expired DEFAULT 0,restarts DEFAULT 0,last_state,UNIQUE(uid,idx));
CREATE TEMP TABLE sandbox(uid PRIMARY KEY,slot,netfd);
CREATE TEMP TABLE mount_errors(uid PRIMARY KEY);
CREATE TEMP TABLE connected(enabled);
CREATE TEMP VIEW free_ip AS
 WITH RECURSIVE ids(n) AS (VALUES(2) UNION ALL SELECT n+1 FROM ids WHERE n<254)
 SELECT n FROM ids WHERE NOT EXISTS(SELECT 1 FROM tasks WHERE (pid>0 OR cid IN (SELECT cid FROM restart_queue)) AND exit_code IS NULL AND slot=n) LIMIT 1;
CREATE TEMP VIEW queued_pods AS SELECT ns,name,doc FROM objects WHERE resource='pods' AND doc->>'$.metadata.uid' IN blocked;
CREATE TEMP TRIGGER schedule AFTER INSERT ON objects WHEN new.resource='pods' BEGIN
 INSERT INTO queued_pods VALUES(new.ns,new.name,new.doc);
END;
CREATE TEMP TRIGGER try_schedule INSTEAD OF INSERT ON queued_pods BEGIN
 DELETE FROM blocked WHERE uid=new.doc->>'$.metadata.uid';
 INSERT INTO blocked SELECT new.doc->>'$.metadata.uid' WHERE EXISTS(
   SELECT 1 FROM json_each(new.doc,'$.spec.volumes') v WHERE json_type(v.value,'$.persistentVolumeClaim')='object'
   AND NOT EXISTS(SELECT 1 FROM local_claims c WHERE c.ns=new.ns AND c.name=v.value->>'$.persistentVolumeClaim.claimName'));
 INSERT INTO placement SELECT new.doc->>'$.metadata.uid',coalesce(pc.doc->>'$.value',0),
   coalesce(pc.doc->>'$.preemptionPolicy','PreemptLowerPriority')<>'Never'
 FROM (SELECT 1) LEFT JOIN objects pc ON pc.resource='priorityclasses'
   AND pc.name=new.doc->>'$.spec.priorityClassName' WHERE new.doc->>'$.metadata.uid' NOT IN blocked;
 INSERT INTO sandbox(uid,slot) SELECT new.doc->>'$.metadata.uid',
   CASE WHEN EXISTS(SELECT 1 FROM connected) THEN (SELECT n FROM free_ip) END
   WHERE new.doc->>'$.metadata.uid' NOT IN blocked;
 INSERT INTO tasks(uid,idx,cid,container_name,ref,slot,passed)
 SELECT uid,c.key,uuid_v4(),c.value->>'$.name',c.value->>'$.image',slot,json_type(c.value,'$.readinessProbe') IS NULL
 FROM sandbox,json_each(new.doc,'$.spec.containers') c;
 -- Negative positions keep init tasks before every application container.
 INSERT INTO tasks(uid,idx,cid,container_name,ref,slot)
 SELECT uid,c.key-json_array_length(new.doc,'$.spec.initContainers'),uuid_v4(),
   c.value->>'$.name',c.value->>'$.image',slot
 FROM sandbox,json_each(new.doc,'$.spec.initContainers') c;
 SELECT start_group(new.doc->>'$.metadata.uid',0) WHERE EXISTS(SELECT 1 FROM sandbox);
 UPDATE objects SET doc=json_set(doc,'$.spec.nodeName','local',
   '$.metadata.resourceVersion',cast((SELECT rv FROM revision) AS TEXT),
   '$.spec.priority',(SELECT priority FROM placement),
   '$.spec.terminationGracePeriodSeconds',coalesce(doc->>'$.spec.terminationGracePeriodSeconds',30),'$.status',
   json(CASE WHEN slot IS NULL AND EXISTS(SELECT 1 FROM connected) THEN '{"phase":"Pending","reason":"PodCIDRExhausted"}'
     WHEN sandbox.uid IN mount_errors THEN json_object('phase','Pending','containerStatuses',
       json((SELECT json_group_array(json_object('name',container_name,'image',ref,'ready',json('false'),
          'restartCount',0,'state',json('{"waiting":{"reason":"CreateContainerConfigError","message":"Cannot resolve volume mount"}}')) ORDER BY idx)
        FROM tasks t WHERE t.uid=sandbox.uid)))
     WHEN EXISTS(SELECT 1 FROM tasks t WHERE t.uid=sandbox.uid AND pid<=0) THEN '{"phase":"Pending","reason":"ImageUnavailable"}'
     WHEN slot IS NOT NULL THEN json_object('phase','Pending','reason','ContainerCreating',
       'hostIP','10.42.0.1','hostIPs',json_array(json_object('ip','10.42.0.1'),json_object('ip','fd42::1')),
       'podIP','10.42.0.'||slot,'podIPs',json_array(json_object('ip','10.42.0.'||slot),json_object('ip',printf('fd42::%x',slot))))
     ELSE '{"phase":"Pending","reason":"ContainerCreating"}' END),
     '$.status.startTime',strftime('%FT%H:%M:%fZ','now'))
 FROM sandbox WHERE resource='pods' AND name=new.name AND ns=new.ns;
 UPDATE objects SET doc=json_set(doc,'$.status',json('{"phase":"Pending","conditions":[{"type":"PodScheduled","status":"False","reason":"Unschedulable"}]}'))
 WHERE resource='pods' AND name=new.name AND ns=new.ns AND new.doc->>'$.metadata.uid' IN blocked;
 UPDATE tasks SET running=0 WHERE uid=new.doc->>'$.metadata.uid' AND idx=-1
   AND uid NOT IN mount_errors;
 DELETE FROM sandbox;
 DELETE FROM placement;
END;

CREATE TEMP VIEW container_states AS
 SELECT t.*,json_object(
   'name',container_name,'image',ref,'imageID',(SELECT image->>'$.digest' FROM images WHERE reference=ref),
   'containerID',iif(pid>0,'crun://'||cid,''),
   'ready',json(iif(iif(idx<0,exit_code=0,passed AND running AND post_done AND exit_code IS NULL),'true','false')),
   'started',json(iif(running AND post_done AND exit_code IS NULL,'true','false')),'restartCount',restarts,
   'lastState',json(coalesce(last_state,'{}')),
   'state',json(CASE WHEN exit_code IS NOT NULL THEN json_object('terminated',json_object(
     'exitCode',exit_code,'reason',iif(exit_code=0,'Completed','Error'),'startedAt',started_at,'finishedAt',finished_at))
    WHEN running THEN json_object('running',json_object('startedAt',started_at))
    WHEN cid IN (SELECT cid FROM restart_queue) THEN '{"waiting":{"reason":"CrashLoopBackOff"}}'
    WHEN EXISTS(SELECT 1 FROM tasks i WHERE i.uid=t.uid AND i.idx<0 AND i.exit_code IS NOT 0)
     THEN '{"waiting":{"reason":"PodInitializing"}}'
    ELSE '{"waiting":{"reason":"ContainerCreating"}}' END)) AS status
 FROM tasks t;

CREATE TEMP VIEW pod_state AS
 SELECT uid,max(expired) AS deadline_exceeded,
 CASE WHEN max(idx<0 AND exit_code<>0) OR max(expired) THEN 'Failed'
      WHEN count(exit_code)=count(*) THEN iif(max(exit_code)=0,'Succeeded','Failed')
      WHEN min(running OR exit_code IS NOT NULL) THEN 'Running' ELSE 'Pending' END AS phase,
 min(passed AND running AND post_done AND exit_code IS NULL) FILTER(WHERE idx>=0) AS ready,
 group_concat(container_name,' ' ORDER BY idx) FILTER(WHERE idx<0 AND exit_code IS NOT 0) AS incomplete,
 json_group_array(json(status) ORDER BY idx) FILTER(WHERE idx<0) AS init_statuses,
 json_group_array(json(status) ORDER BY idx) FILTER(WHERE idx>=0) AS statuses
 FROM container_states GROUP BY uid;

CREATE TEMP TRIGGER task_state AFTER UPDATE OF running,exit_code,passed,post_done ON tasks BEGIN
 SELECT remove_pid(new.cid) WHERE new.exit_code IS NOT NULL AND EXISTS(SELECT 1 FROM images);
 UPDATE revision SET rv=rv+1 WHERE EXISTS(
   SELECT 1 FROM objects WHERE resource='pods' AND doc->>'$.metadata.uid'=new.uid);
 UPDATE objects SET doc=json_set(doc,
    '$.metadata.resourceVersion',cast((SELECT rv FROM revision) AS TEXT),
    '$.status.phase',phase,'$.status.reason',iif(deadline_exceeded,'DeadlineExceeded',NULL),
    '$.status.conditions',json_insert(json_array(
      json_object('type','PodScheduled','status','True'),json_object('type','Initialized',
       'status',iif(incomplete IS NULL,'True','False'),
       'lastTransitionTime',coalesce((SELECT value->>'$.lastTransitionTime' FROM json_each(doc,'$.status.conditions')
        WHERE value->>'$.type'='Initialized' AND value->>'$.status'=iif(incomplete IS NULL,'True','False')),strftime('%FT%TZ','now')),
       'reason',iif(incomplete IS NULL,'','ContainersNotInitialized'),
       'message',coalesce('containers with incomplete status: ['||incomplete||']','')),
      json_object('type','ContainersReady','status',iif(ready,'True','False')),
      json_object('type','Ready','status',iif(ready,'True','False'),'lastTransitionTime',coalesce(
        (SELECT value->>'$.lastTransitionTime' FROM json_each(doc,'$.status.conditions')
          WHERE value->>'$.type'='Ready' AND value->>'$.status'=iif(ready,'True','False')),strftime('%FT%TZ','now')))),
      iif(doc->>'$.metadata.deletionTimestamp' IS NOT NULL,'$[#]','$[0]'),
      json(coalesce((SELECT value FROM json_each(doc,'$.status.conditions') WHERE value->>'$.type'='DisruptionTarget'),
        '{"type":"PodScheduled","status":"True"}'))),
    '$.status.containerStatuses',json(statuses),'$.status.initContainerStatuses',json(init_statuses))
 FROM pod_state WHERE pod_state.uid=new.uid AND resource='pods' AND doc->>'$.metadata.uid'=new.uid;
 DELETE FROM deadlines WHERE uid=new.uid AND ((new.idx<0 AND new.exit_code<>0) OR NOT EXISTS(
   SELECT 1 FROM tasks WHERE uid=new.uid AND exit_code IS NULL));
 DELETE FROM tasks WHERE cid=new.cid AND new.exit_code IS NOT NULL
  AND NOT EXISTS(SELECT 1 FROM objects WHERE resource='pods' AND doc->>'$.metadata.uid'=new.uid);
END;

-- No container has started when subpath resolution fails. Re-evaluate the
-- entire Pod with a fresh environment when Downward API inputs change.
CREATE TEMP TRIGGER retry_mount AFTER UPDATE OF doc ON objects
 WHEN new.resource='pods' AND new.doc->>'$.metadata.uid' IN mount_errors
 AND (new.doc->'$.metadata.annotations' IS NOT old.doc->'$.metadata.annotations'
   OR new.doc->'$.metadata.labels' IS NOT old.doc->'$.metadata.labels') BEGIN
 DELETE FROM mount_errors WHERE uid=new.doc->>'$.metadata.uid';
 DELETE FROM volumes WHERE uid IN(SELECT cid FROM tasks WHERE uid=new.doc->>'$.metadata.uid');
 DELETE FROM empty_dirs WHERE uid=new.doc->>'$.metadata.uid';
 DELETE FROM tasks WHERE uid=new.doc->>'$.metadata.uid';
 INSERT INTO queued_pods VALUES(new.ns,new.name,new.doc);
END;

CREATE TEMP TRIGGER unschedule AFTER DELETE ON objects WHEN old.resource='pods' BEGIN
 DELETE FROM mount_errors WHERE uid=old.doc->>'$.metadata.uid';
 DELETE FROM blocked WHERE uid=old.doc->>'$.metadata.uid';
 INSERT INTO hook_requests(id,cid,stopping,action,grace)
 SELECT uuid_v4(),cid,1,container->'$.lifecycle.preStop',grace FROM tasks JOIN lifecycle USING(cid)
 WHERE uid=old.doc->>'$.metadata.uid' AND running AND exit_code IS NULL
   AND grace>0 AND json_type(container,'$.lifecycle.preStop')='object';
 SELECT stop(pid) FROM tasks WHERE uid=old.doc->>'$.metadata.uid' AND exit_code IS NULL
   AND cid NOT IN(SELECT cid FROM hook_requests WHERE stopping);
 DELETE FROM volumes WHERE uid IN(SELECT cid FROM tasks WHERE uid=old.doc->>'$.metadata.uid'
   AND cid NOT IN(SELECT cid FROM hook_requests WHERE stopping));
 DELETE FROM empty_dirs WHERE uid=old.doc->>'$.metadata.uid' AND NOT EXISTS(
   SELECT 1 FROM tasks t JOIN hook_requests h USING(cid) WHERE t.uid=empty_dirs.uid AND stopping);
 SELECT close_fd(fd) FROM pod_logs WHERE uid IN(SELECT cid FROM tasks WHERE uid=old.doc->>'$.metadata.uid') AND fd>2;
 DELETE FROM pod_logs WHERE uid IN(SELECT cid FROM tasks WHERE uid=old.doc->>'$.metadata.uid');
 -- Keep a terminating process's slot reserved until waitpid reports exit.
 DELETE FROM tasks WHERE uid=old.doc->>'$.metadata.uid' AND (pid IS NULL OR pid<=0 OR exit_code IS NOT NULL);
END;

CREATE TEMP TABLE deadlines(uid PRIMARY KEY,due);
CREATE TEMP VIEW next_deadline AS
 SELECT coalesce(min(2147483647,max(0,cast((min(due)-unixepoch('subsec'))*1000 AS INTEGER)+1)),-1) AS delay
 FROM (SELECT due FROM deadlines UNION ALL SELECT due FROM job_retries UNION ALL SELECT due FROM restart_queue UNION ALL SELECT due FROM stop_deadlines);
CREATE TEMP TRIGGER deadline_update AFTER UPDATE OF doc ON objects
 WHEN new.resource='pods' AND new.doc->>'$.spec.activeDeadlineSeconds' IS NOT NULL AND
 (old.doc->>'$.spec.activeDeadlineSeconds' IS NOT new.doc->>'$.spec.activeDeadlineSeconds'
  OR old.doc->>'$.status.startTime' IS NULL) AND new.doc->>'$.status.startTime' IS NOT NULL BEGIN
 INSERT OR REPLACE INTO deadlines VALUES(new.doc->>'$.metadata.uid',
   unixepoch(new.doc->>'$.status.startTime','subsec')+new.doc->>'$.spec.activeDeadlineSeconds');
 SELECT arm_deadline(delay) FROM next_deadline;
END;
CREATE TEMP TRIGGER deadline_cleanup AFTER DELETE ON tasks BEGIN
 DELETE FROM deadlines WHERE uid=old.uid;
END;

-- A retry keeps the Pod's sandbox address and disk-backed emptyDirs.
CREATE TEMP TABLE launch_batch(cid PRIMARY KEY);
CREATE TEMP VIEW launch_group AS SELECT ns,doc,0 AS retry FROM objects WHERE false;
CREATE TEMP TRIGGER launch_tasks INSTEAD OF INSERT ON launch_group BEGIN
 -- Launch one init task at a time. Only after the last success can all
 -- waiting application tasks enter the same shared network namespace.
 INSERT INTO launch_batch SELECT cid FROM tasks t
 WHERE t.uid=new.doc->>'$.metadata.uid' AND t.pid IS NULL AND t.exit_code IS NULL
 AND NOT EXISTS(SELECT 1 FROM tasks i WHERE i.uid=t.uid AND i.idx<0 AND i.idx<t.idx AND i.exit_code IS NOT 0);
 INSERT INTO workload
 SELECT cid,new.ns,new.doc,
   CASE WHEN idx<0 THEN new.doc->('$.spec.initContainers[#'||idx||']')
        ELSE new.doc->('$.spec.containers['||idx||']') END,slot,image
 FROM tasks t JOIN images ON reference=t.ref WHERE cid IN launch_batch AND slot IS NOT NULL;
 INSERT INTO lifecycle SELECT uid,container,max(0,coalesce(doc->>'$.spec.terminationGracePeriodSeconds',30))
 FROM workload WHERE json_type(container,'$.lifecycle')='object';
 UPDATE tasks SET post_done=0 WHERE cid IN(SELECT cid FROM lifecycle
   WHERE json_type(container,'$.lifecycle.postStart')='object') AND cid IN launch_batch;
 INSERT INTO node_dirs
 SELECT new.ns,v.value->>'$.hostPath.path',new_volume(493)
 FROM json_each(new.doc,'$.spec.volumes') v
 WHERE v.value->>'$.hostPath.type'='DirectoryOrCreate' AND v.value->>'$.hostPath.path' GLOB '/tmp/?*'
   AND v.value->>'$.hostPath.path' NOT GLOB '*//*' AND v.value->>'$.hostPath.path' NOT GLOB '*/..*'
   AND v.value->>'$.hostPath.path' NOT GLOB '*/./*' AND EXISTS(SELECT 1 FROM workload)
   AND NOT EXISTS(SELECT 1 FROM node_dirs WHERE ns=new.ns AND path=v.value->>'$.hostPath.path')
 GROUP BY v.value->>'$.hostPath.path';
 INSERT INTO empty_dirs
 SELECT new.doc->>'$.metadata.uid',v.value->>'$.name',d.source,1
 FROM json_each(new.doc,'$.spec.volumes') v JOIN node_dirs d
 ON d.ns=new.ns AND d.path=v.value->>'$.hostPath.path'
 WHERE NOT new.retry AND v.value->>'$.hostPath.type' IN ('DirectoryOrCreate','Directory');
 INSERT INTO claim_dirs(uid,source)
 SELECT c.uid,new_volume(493) FROM json_each(new.doc,'$.spec.volumes') v JOIN local_claims c
 ON c.ns=new.ns AND c.name=v.value->>'$.persistentVolumeClaim.claimName'
 WHERE NOT EXISTS(SELECT 1 FROM claim_dirs d WHERE d.uid=c.uid) AND EXISTS(SELECT 1 FROM workload)
 GROUP BY c.uid;
 INSERT INTO empty_dirs
 SELECT new.doc->>'$.metadata.uid',v.value->>'$.name',d.source,1
 FROM json_each(new.doc,'$.spec.volumes') v JOIN local_claims c
 ON c.ns=new.ns AND c.name=v.value->>'$.persistentVolumeClaim.claimName'
 JOIN claim_dirs d USING(uid) WHERE NOT new.retry;
 INSERT INTO empty_dirs(uid,name,source) SELECT new.doc->>'$.metadata.uid',v.value->>'$.name',new_volume(511)
 FROM json_each(new.doc,'$.spec.volumes') v
 WHERE NOT new.retry AND json_type(v.value,'$.emptyDir')='object' AND v.value->>'$.emptyDir.medium' IS NOT 'Memory'
 AND EXISTS(SELECT 1 FROM workload);
 INSERT INTO volumes
 SELECT w.uid,w.ns,m.key,w.container,v.value,m.value->>'$.mountPath',
    CASE WHEN json_type(v.value,'$.emptyDir') IS NULL AND json_type(v.value,'$.hostPath') IS NULL AND json_type(v.value,'$.persistentVolumeClaim') IS NULL THEN new_volume(493) END,
    CASE WHEN coalesce(m.value->>'$.subPathExpr','')='' THEN coalesce(m.value->>'$.subPath','')
      WHEN coalesce(m.value->>'$.subPath','')='' THEN
        nullif(expand_vars(m.value->>'$.subPathExpr',(SELECT vars FROM process_env WHERE uid=w.uid),1),'') END,
    max(coalesce(m.value->>'$.readOnly',0),coalesce(v.value->>'$.persistentVolumeClaim.readOnly',0))
 FROM workload w,json_each(w.container,'$.volumeMounts') m
 JOIN json_each(w.doc,'$.spec.volumes') v ON v.value->>'$.name'=m.value->>'$.name'
 WHERE coalesce(json_type(v.value,'$.configMap'),json_type(v.value,'$.secret'),json_type(v.value,'$.projected'),
                json_type(v.value,'$.downwardAPI'),json_type(v.value,'$.emptyDir'),json_type(v.value,'$.hostPath'),json_type(v.value,'$.persistentVolumeClaim'))='object';
 -- Share one private directory for all generated files in a container.
 INSERT INTO volumes
 WITH paths(idx,path) AS (VALUES(-1,'hosts'),(-2,'resolv.conf'),(-3,'hostname')),
 wanted AS MATERIALIZED (
   SELECT w.uid,w.ns,f.idx,f.path FROM workload w CROSS JOIN paths f
   WHERE NOT EXISTS(SELECT 1 FROM volumes v WHERE v.uid=w.uid AND v.destination='/etc/'||f.path)
 ), sources AS MATERIALIZED (SELECT uid,new_volume(493) AS source FROM wanted GROUP BY uid)
 SELECT uid,ns,idx,'{}','{}','/etc/'||path,source,path,1 FROM wanted JOIN sources USING(uid);
 INSERT INTO files
 SELECT f.uid,f.idx,f.path,f.data,420 FROM pod_files f JOIN volumes v USING(uid,idx);
 INSERT OR REPLACE INTO files SELECT * FROM object_files WHERE uid IN (SELECT uid FROM workload);
 -- Only explicitly configured service account identities can be projected.
 INSERT OR REPLACE INTO files
 SELECT v.uid,v.idx,v.src->>'$.serviceAccountToken.path',t.token,v.mode
 FROM volume_sources v JOIN workload w USING(uid)
 JOIN tokens t ON t.principal='system:serviceaccount:'||w.ns||':'||
     coalesce(nullif(w.doc->>'$.spec.serviceAccountName',''),'default')
 WHERE v.src->>'$.serviceAccountToken.path' IS NOT NULL
 AND coalesce(v.src->>'$.serviceAccountToken.audience','')='';
 INSERT OR REPLACE INTO files SELECT * FROM downward_files WHERE uid IN (SELECT uid FROM workload);
 INSERT INTO submounts
 SELECT v.uid,v.idx,CASE WHEN d.source IS NOT NULL AND prepare_subdir(d.source,v.subpath) THEN d.source END,
   v.source||'/'||f.path
 FROM volumes v JOIN workload w ON w.uid=v.uid
 LEFT JOIN empty_dirs d ON d.uid=new.doc->>'$.metadata.uid' AND d.name=v.volume->>'$.name'
 LEFT JOIN files f ON f.uid=v.uid AND f.idx=v.idx AND f.path=v.subpath
 WHERE v.subpath IS NOT '';
 INSERT INTO mount_errors SELECT new.doc->>'$.metadata.uid'
 WHERE EXISTS(SELECT 1 FROM submounts WHERE directory IS NULL AND file IS NULL)
 OR EXISTS(SELECT 1 FROM volumes v JOIN workload w USING(uid)
    WHERE coalesce(json_type(v.volume,'$.hostPath'),json_type(v.volume,'$.persistentVolumeClaim'))='object' AND NOT EXISTS(
      SELECT 1 FROM empty_dirs d WHERE d.uid=new.doc->>'$.metadata.uid' AND d.name=v.volume->>'$.name' AND d.shared));
 INSERT INTO pod_logs SELECT uid,open_log() FROM workload
 WHERE new.doc->>'$.metadata.uid' NOT IN mount_errors;
 UPDATE sandbox SET netfd=shared_network(slot) WHERE slot IS NOT NULL AND (SELECT count(*) FROM workload)>1 AND uid NOT IN mount_errors;
 UPDATE tasks SET pid=launch(ref,cid,slot,
      (SELECT spec FROM oci_spec WHERE oci_spec.uid=tasks.cid),
      (SELECT fd FROM pod_logs WHERE pod_logs.uid=tasks.cid),(SELECT netfd FROM sandbox),
      (SELECT 'lowerdir='||substr(image->>'$.digest',8)||',upperdir=scratch/upper,workdir=scratch/work,userxattr'
       FROM images WHERE reference=tasks.ref),
      (SELECT nullif(json_group_array(json_array(cast(s.idx AS TEXT),s.directory,v.subpath)),'[]')
       FROM submounts s JOIN volumes v USING(uid,idx) WHERE s.uid=tasks.cid AND s.directory IS NOT NULL))
   WHERE cid IN launch_batch AND uid NOT IN mount_errors
    AND (new.doc->>'$.spec.runtimeClassName' IS NULL OR EXISTS(
      SELECT 1 FROM objects rc WHERE rc.resource='runtimeclasses' AND rc.name=new.doc->>'$.spec.runtimeClassName'
       AND rc.doc->>'$.handler'='crun'));
 DELETE FROM submounts;
 DELETE FROM launch_batch;
 SELECT close_fd(netfd) FROM sandbox WHERE netfd>2;
 DELETE FROM workload;
END;
