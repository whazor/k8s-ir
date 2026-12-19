-- One reconciliation pass per successful workload write. Keep ownership
-- separate from client-supplied metadata so selectors cannot adopt user Pods.
CREATE TABLE IF NOT EXISTS owned(
 ns TEXT, parent TEXT, slot INTEGER, child TEXT UNIQUE, template TEXT,
 PRIMARY KEY(ns,parent,slot)
);
CREATE TEMP VIEW parents AS
 SELECT resource,ns,name,doc,doc->>'$.metadata.uid' AS uid,
   doc->'$.spec.template' AS template,
   CASE WHEN resource='daemonsets' THEN EXISTS(
          SELECT 1 FROM objects n WHERE n.resource='nodes' AND n.name='local'
          AND coalesce(objects.doc->>'$.spec.template.spec.nodeName',n.name)=n.name
          AND NOT EXISTS(SELECT 1 FROM json_each(objects.doc,'$.spec.template.spec.nodeSelector') required
            WHERE NOT EXISTS(SELECT 1 FROM json_each(n.doc,'$.metadata.labels') label
              WHERE label.key=required.key AND label.value=required.value)))
        WHEN resource='deployments' THEN 1
        WHEN resource='jobs' AND doc->>'$.spec.suspend' THEN 0
        WHEN resource='jobs' AND EXISTS(SELECT 1 FROM json_each(doc,'$.status.conditions')
          WHERE value->>'$.type' IN ('Complete','Failed') AND value->>'$.status'='True') THEN 0
        WHEN resource='jobs' THEN min(coalesce(doc->>'$.spec.completions',1),
          coalesce(doc->>'$.spec.parallelism',1)+coalesce(doc->>'$.status.succeeded',0))
        ELSE coalesce(doc->>'$.spec.replicas',1) END AS desired,
   json_array(json_object('kind',doc->>'$.kind','apiVersion',doc->>'$.apiVersion',
     'name',name,'uid',doc->>'$.metadata.uid','controller',json('true'))) AS refs
 FROM objects WHERE resource IN ('deployments','replicasets','replicationcontrollers','daemonsets','jobs');
CREATE TEMP VIEW actual AS
 SELECT a.*,o.resource,o.name,o.doc FROM owned a LEFT JOIN objects o
 ON o.ns=a.ns AND o.doc->>'$.metadata.uid'=a.child;
CREATE TEMP VIEW obsolete AS
 SELECT a.* FROM actual a LEFT JOIN parents p ON p.uid=a.parent
 WHERE p.uid IS NULL OR a.doc IS NULL OR CASE
   WHEN p.resource='deployments' AND a.slot=1 THEN
     p.doc->>'$.spec.strategy.type' IS 'Recreate' OR p.doc->>'$.spec.replicas' IS 0
   ELSE (a.slot>=p.desired AND p.resource<>'jobs')
   OR (p.resource='jobs' AND p.doc->>'$.spec.suspend' AND a.doc->>'$.status.phase' NOT IN ('Succeeded','Failed'))
   OR (p.resource='daemonsets' AND a.doc->>'$.status.phase' IN ('Failed','Succeeded'))
   OR (a.template IS NOT p.template AND NOT (p.resource='daemonsets' AND p.doc->>'$.spec.updateStrategy.type' IS 'OnDelete')) END;
-- Prior failed Pods remain API objects until their owning Job is deleted.
CREATE TABLE IF NOT EXISTS job_history(parent,slot,child PRIMARY KEY);
CREATE INDEX IF NOT EXISTS attempts ON job_history(parent,slot);
CREATE TEMP TABLE job_retries(parent,slot,child PRIMARY KEY,due,ready DEFAULT 0);
-- Only readopt Pods that this server previously created for this Job.
-- Never attach an unrelated Pod based on client-selected labels alone.
CREATE TEMP VIEW job_members AS
 SELECT a.child,p.uid,p.refs,
  NOT EXISTS(SELECT 1 FROM json_each(p.doc,'$.spec.selector.matchLabels') required
    WHERE NOT EXISTS(SELECT 1 FROM json_each(c.doc,'$.metadata.labels') label
      WHERE label.key=required.key AND label.value=required.value)) AS matches
 FROM candidate_objects c JOIN owned a ON a.child=c.doc->>'$.metadata.uid'
 JOIN parents p ON a.parent=p.uid AND p.ns=c.ns
 WHERE c.resource='pods' AND p.resource='jobs';
CREATE TEMP VIEW pod_documents(resource,ns,name,doc,parent,slot) AS
SELECT 'pods',p.ns,substr(p.name,1,50)||'-'||substr(a.child,1,10),
   json_set(CASE WHEN p.resource='jobs' AND p.doc->>'$.spec.completionMode'='Indexed' THEN
     json_set(p.template,
       '$.metadata.annotations."batch.kubernetes.io/job-completion-index"',cast(a.slot AS TEXT),
       '$.metadata.labels."batch.kubernetes.io/job-completion-index"',cast(a.slot AS TEXT),
       '$.spec.hostname',p.name||'-'||a.slot,
       '$.metadata.annotations."batch.kubernetes.io/job-index-failure-count"',
          cast((SELECT count(*) FROM job_history h WHERE h.parent=a.parent AND h.slot=a.slot) AS TEXT),
       '$.spec.containers[0].env',json_insert(coalesce(p.template->'$.spec.containers[0].env','[]'),'$[#]',
          json_object('name','JOB_COMPLETION_INDEX','value',cast(a.slot AS TEXT))))
     WHEN p.resource='daemonsets' THEN json_set(p.template,'$.metadata.labels."controller-revision-hash"',
       printf('%08x',template_hash(p.template)&4294967295))
     ELSE p.template END,'$.kind','Pod','$.apiVersion','v1',
     '$.metadata.name',substr(p.name,1,50)||'-'||substr(a.child,1,10),
     '$.metadata.namespace',p.ns,'$.metadata.uid',a.child,'$.metadata.ownerReferences',json(p.refs),
     '$.metadata.resourceVersion',cast(rv AS TEXT),'$.metadata.creationTimestamp',strftime('%FT%TZ','now')),
   a.parent,a.slot
 FROM parents p JOIN owned a ON a.parent=p.uid CROSS JOIN revision;

-- Keep completed Pods in their original slots. A success frees one worker
-- for the next completion, up to the Job's requested completion count.
-- Match exit-code rules in policy order. An index with a FailIndex
-- decision is terminal even if the per-index retry budget is not exhausted.
CREATE TEMP VIEW job_actions AS
 SELECT a.parent,a.slot,a.doc->>'$.status.phase' AS phase,
  (SELECT rule.value->>'$.action' FROM json_each(p.doc,'$.spec.podFailurePolicy.rules') rule
   WHERE EXISTS(SELECT 1 FROM json_each(rule.value,'$.onPodConditions') pat
    JOIN json_each(a.doc,'$.status.conditions') cond ON cond.value->>'$.type'=pat.value->>'$.type'
     AND cond.value->>'$.status'=coalesce(pat.value->>'$.status','True'))
   OR EXISTS(SELECT 1 FROM json_each(a.doc,'$.status.containerStatuses') c
    WHERE c.value->>'$.state.terminated.exitCode'<>0
    AND coalesce(rule.value->>'$.onExitCodes.containerName',c.value->>'$.name')=c.value->>'$.name'
    AND (rule.value->>'$.onExitCodes.operator'='In')=EXISTS(
     SELECT 1 FROM json_each(rule.value,'$.onExitCodes.values') codes
     WHERE codes.value=c.value->>'$.state.terminated.exitCode'))
   ORDER BY rule.key LIMIT 1) AS decision
 FROM actual a JOIN parents p ON a.parent=p.uid WHERE p.resource='jobs' AND a.doc IS NOT NULL;
-- Evicted Pods disappear before SIGCHLD. Apply the same ordered policy
-- while their DisruptionTarget condition and ownership are still available.
CREATE TEMP TRIGGER job_disrupted BEFORE DELETE ON objects
 WHEN old.resource='pods' AND old.doc->>'$.status.phase' NOT IN ('Succeeded','Failed')
 AND EXISTS(SELECT 1 FROM json_each(old.doc,'$.status.conditions')
    WHERE value->>'$.type'='DisruptionTarget' AND value->>'$.status'='True') BEGIN
 INSERT OR IGNORE INTO job_history SELECT o.parent,o.slot,o.child FROM owned o
 JOIN job_actions a USING(parent,slot)
 WHERE o.child=old.doc->>'$.metadata.uid' AND a.decision IS NOT 'Ignore';
END;
CREATE TEMP VIEW job_results AS
 SELECT a.parent,a.slot,a.phase,
  CASE WHEN a.phase='Failed' AND a.decision IS NULL AND p.doc->>'$.spec.backoffLimitPerIndex' IS NOT NULL
       THEN iif((SELECT count(*) FROM job_history h WHERE h.parent=a.parent AND h.slot=a.slot)
                 >=p.doc->>'$.spec.backoffLimitPerIndex','FailIndex','Retry')
       ELSE a.decision END AS decision
 FROM job_actions a JOIN parents p ON p.uid=a.parent;

-- A policy rule counts successes only within its optional comma-separated
-- list of indexes and inclusive ranges. Without a count, all must succeed.
CREATE TEMP VIEW successful_policies AS
 WITH rules AS (
  SELECT p.uid,r.key AS rule,r.value->>'$.succeededCount' AS target,
    coalesce(r.value->>'$.succeededIndexes','0-'||(p.doc->>'$.spec.completions'-1)) AS indices
  FROM parents p,json_each(p.doc,'$.spec.successPolicy.rules') r WHERE p.resource='jobs'
 ), spans AS (
  SELECT uid,rule,target,cast(part.value AS INTEGER) AS lo,
    cast(substr(part.value,instr(part.value,'-')+1) AS INTEGER) AS hi
  FROM rules,json_each('['||replace(json_quote(indices),',','","')||']') part
 )
 SELECT uid FROM spans s GROUP BY uid,rule
 HAVING sum((SELECT count(*) FROM job_results a WHERE a.parent=s.uid AND a.phase='Succeeded'
             AND a.slot BETWEEN s.lo AND s.hi))>=coalesce(target,sum(hi-lo+1));

CREATE TEMP VIEW job_totals AS
 SELECT p.ns,p.name,p.uid,coalesce(p.doc->>'$.spec.completions',1) AS completions,
  coalesce(p.doc->>'$.spec.parallelism',1) AS parallelism,p.doc->>'$.spec.completionMode' IS 'Indexed' AS indexed_mode,
  p.uid IN successful_policies AS policy_met,p.doc->>'$.spec.suspend' AS suspended,
  coalesce(p.doc->>'$.spec.maxFailedIndexes',64) AS max_failed,
  (SELECT count(*) FROM job_history h WHERE h.parent=p.uid) AS prior_failed,
  (SELECT count(*) FROM actual o WHERE o.parent=p.uid AND EXISTS(SELECT 1 FROM json_each(o.doc,'$.status.conditions')
    WHERE value->>'$.type'='Ready' AND value->>'$.status'='True')) AS ready,
  count(a.slot) AS total,
  count(*) FILTER(WHERE a.phase='Succeeded') AS succeeded,
  count(*) FILTER(WHERE a.phase='Failed') AS failed,
  count(*) FILTER(WHERE a.phase='Failed' AND a.decision='FailIndex') AS failed_indices,
  count(*) FILTER(WHERE a.phase='Failed' AND a.decision='Retry') AS retrying,
  count(*) FILTER(WHERE a.phase='Failed' AND a.decision='FailJob') AS fatal
 FROM parents p LEFT JOIN job_results a ON a.parent=p.uid WHERE p.resource='jobs' GROUP BY p.uid;
CREATE TEMP VIEW index_ranges AS
 WITH numbered AS (
  SELECT parent,phase,slot,slot-row_number() OVER (PARTITION BY parent,phase ORDER BY slot) AS series
  FROM job_results WHERE phase='Succeeded' OR (phase='Failed' AND decision='FailIndex')
 ), ranges AS (
  SELECT parent,phase,min(slot) AS lo,max(slot) AS hi FROM numbered GROUP BY parent,phase,series
 )
 SELECT parent,phase,group_concat(CASE WHEN lo=hi THEN lo WHEN hi=lo+1 THEN lo||','||hi
   ELSE lo||'-'||hi END,',' ORDER BY lo) AS indices FROM ranges GROUP BY parent,phase;
CREATE TEMP VIEW job_progress AS
 SELECT ns,name,uid,json_object('active',total-succeeded-failed,'succeeded',succeeded,'failed',failed+prior_failed,
  'ready',ready,'terminating',0,
  'completedIndexes',CASE WHEN indexed_mode THEN coalesce(
    (SELECT indices FROM index_ranges WHERE parent=uid AND phase='Succeeded'),'') END,
  'failedIndexes',CASE WHEN indexed_mode THEN (SELECT indices FROM index_ranges WHERE parent=uid AND phase='Failed') END,
  'conditions',json(CASE WHEN policy_met THEN
    '[{"type":"SuccessCriteriaMet","status":"True","reason":"SuccessPolicy"},{"type":"Complete","status":"True","reason":"SuccessPolicy"}]'
    WHEN suspended THEN '[{"type":"Suspended","status":"True","reason":"JobSuspended"}]'
    WHEN succeeded>=completions THEN '[{"type":"Complete","status":"True","reason":"CompletionsReached"}]'
    WHEN failed>0 AND total=succeeded+failed AND retrying=0 THEN json_array(json_object('type','Failed','status','True','reason',
      CASE WHEN fatal THEN 'PodFailurePolicy' WHEN failed_indices>max_failed THEN 'MaxFailedIndexesExceeded' WHEN failed_indices THEN 'FailedIndexes' ELSE 'BackoffLimitExceeded' END))
    ELSE '[]' END)) AS status FROM job_totals;
CREATE TEMP TRIGGER job_change AFTER UPDATE OF doc ON objects
 WHEN new.resource='pods' AND
 ((new.doc->>'$.status.phase'='Running' AND new.doc->'$.status.conditions' IS NOT old.doc->'$.status.conditions')
 OR (new.doc->>'$.status.phase' IN ('Succeeded','Failed') AND old.doc->>'$.status.phase' IS NOT new.doc->>'$.status.phase'))
 AND EXISTS(SELECT 1 FROM owned a JOIN objects j ON j.resource='jobs' AND j.ns=a.ns AND j.doc->>'$.metadata.uid'=a.parent
            WHERE a.child=new.doc->>'$.metadata.uid') BEGIN
 SELECT job_event(new.doc->>'$.metadata.uid',new.doc->>'$.status.phase'<>'Running');
END;
CREATE TEMP VIEW job_events AS SELECT child AS uid,0 AS finished FROM owned WHERE false;
CREATE TEMP TRIGGER job_ready INSTEAD OF INSERT ON job_events WHEN NOT new.finished BEGIN
 UPDATE objects SET doc=json_set(objects.doc,'$.status.ready',j.ready,'$.metadata.resourceVersion',cast(rv AS TEXT))
 FROM job_totals j CROSS JOIN revision WHERE objects.resource='jobs' AND objects.ns=j.ns AND objects.name=j.name
 AND j.uid=(SELECT parent FROM owned WHERE child=new.uid) AND objects.doc->>'$.status.ready' IS NOT j.ready;
END;
CREATE TEMP TRIGGER job_exit INSTEAD OF INSERT ON job_events WHEN new.finished BEGIN
 INSERT INTO job_retries(parent,slot,child,due)
 SELECT o.parent,o.slot,o.child,unixepoch('now','subsec')+min(360,10 << min(6,(
   SELECT count(*) FROM job_history h WHERE h.parent=o.parent AND h.slot=o.slot)))
 FROM owned o JOIN job_results r USING(parent,slot)
 WHERE o.child=new.uid AND r.decision='Retry';
 SELECT arm_deadline(delay) FROM next_deadline WHERE EXISTS(SELECT 1 FROM job_retries);
 INSERT INTO owned
 SELECT p.ns,p.uid,coalesce((SELECT max(slot)+1 FROM owned WHERE parent=p.uid),0),uuid_v4(),p.template
 FROM job_totals j JOIN parents p ON p.uid=j.uid
 WHERE p.uid=(SELECT parent FROM owned WHERE child=new.uid)
  AND NOT coalesce(j.suspended,0) AND NOT j.policy_met AND j.failed_indices<=j.max_failed
  AND j.failed=j.failed_indices+j.retrying AND j.total<j.completions
  AND j.total-j.succeeded-j.failed_indices<j.parallelism;
 INSERT INTO objects
 SELECT d.resource,d.ns,d.name,d.doc FROM pod_documents d
 WHERE d.parent=(SELECT parent FROM owned WHERE child=new.uid)
  AND EXISTS(SELECT 1 FROM parents p WHERE p.uid=d.parent AND p.resource='jobs')
  AND NOT EXISTS(SELECT 1 FROM objects o WHERE o.resource='pods' AND o.ns=d.ns AND o.name=d.name);
 -- Stop unfinished siblings when a terminal policy wins before all indexes.
 DELETE FROM objects WHERE resource='pods' AND doc->>'$.metadata.uid' IN (
   SELECT a.child FROM actual a JOIN job_totals j ON a.parent=j.uid
   WHERE j.uid=(SELECT parent FROM owned WHERE child=new.uid)
    AND (j.policy_met OR j.fatal OR j.failed_indices>j.max_failed)
    AND a.doc->>'$.status.phase' NOT IN ('Succeeded','Failed'));
 DELETE FROM job_retries WHERE parent=(SELECT parent FROM owned WHERE child=new.uid)
   AND parent IN(SELECT uid FROM job_totals WHERE policy_met OR fatal OR failed_indices>max_failed);
 UPDATE objects SET doc=json_set(objects.doc,'$.status',json(j.status),
   '$.metadata.resourceVersion',cast(rv AS TEXT))
 FROM job_progress j CROSS JOIN revision WHERE objects.resource='jobs'
 AND objects.name=j.name AND objects.ns=j.ns AND j.uid=(SELECT parent FROM owned WHERE child=new.uid);
END;
CREATE TEMP TRIGGER retry_index AFTER UPDATE OF ready ON job_retries WHEN new.ready BEGIN
 DELETE FROM job_retries WHERE child=new.child;
 INSERT INTO job_history SELECT parent,slot,child FROM owned WHERE child=new.child;
 UPDATE owned SET child=uuid_v4() WHERE child=new.child;
 UPDATE revision SET rv=rv+1;
 INSERT INTO objects SELECT resource,ns,name,doc FROM pod_documents
 WHERE parent=new.parent AND slot=new.slot AND NOT EXISTS(
   SELECT 1 FROM objects WHERE resource='pods' AND ns=pod_documents.ns AND name=pod_documents.name);
 UPDATE objects SET doc=json_set(objects.doc,'$.status',json(j.status),'$.metadata.resourceVersion',cast(rv AS TEXT))
 FROM job_progress j CROSS JOIN revision WHERE objects.resource='jobs'
 AND objects.name=j.name AND objects.ns=j.ns AND j.uid=new.parent;
END;
CREATE TEMP TRIGGER forget_job AFTER DELETE ON objects WHEN old.resource='jobs' BEGIN
 DELETE FROM job_retries WHERE parent=old.doc->>'$.metadata.uid';
 DELETE FROM objects WHERE resource='pods' AND ns=old.ns AND doc->>'$.metadata.uid' IN
   (SELECT child FROM job_history WHERE parent=old.doc->>'$.metadata.uid');
 DELETE FROM job_history WHERE parent=old.doc->>'$.metadata.uid';
END;
CREATE TEMP TRIGGER forget_ownership AFTER DELETE ON objects WHEN old.resource='namespaces' BEGIN
 DELETE FROM owned WHERE ns=old.name;
END;

-- Deployment slot 0 tracks the requested template. Slot 1 keeps the previous
-- serving ReplicaSet while the new Pods start. A revert promotes that exact
-- ReplicaSet (and its live Pods), leaving the rejected revision for pruning.
CREATE TEMP TRIGGER deployment_revision BEFORE UPDATE OF doc ON objects
 WHEN new.resource='deployments' AND old.doc->'$.spec.template' IS NOT new.doc->'$.spec.template'
 AND new.doc->>'$.spec.strategy.type' IS NOT 'Recreate'
 AND coalesce(new.doc->>'$.spec.replicas',1)>0 BEGIN
 UPDATE owned SET slot=2 WHERE parent=new.doc->>'$.metadata.uid' AND slot=0
   AND EXISTS(SELECT 1 FROM owned WHERE parent=new.doc->>'$.metadata.uid'
              AND slot=1 AND template=new.doc->'$.spec.template');
 UPDATE owned SET slot=0 WHERE parent=new.doc->>'$.metadata.uid' AND slot=1
   AND template=new.doc->'$.spec.template';
 UPDATE owned SET slot=1 WHERE parent=new.doc->>'$.metadata.uid' AND slot=0
   AND template IS NOT new.doc->'$.spec.template'
   AND NOT EXISTS(SELECT 1 FROM owned WHERE parent=new.doc->>'$.metadata.uid' AND slot=1)
   AND child IN (SELECT doc->>'$.metadata.uid' FROM objects WHERE resource='replicasets'
                 AND ns=new.ns AND doc->>'$.status.readyReplicas'>0);
END;

-- Resolve the integer or percentage budgets against desired replicas.
-- Surge rounds up, unavailability rounds down. Do not grow the old set.
CREATE TEMP VIEW deployment_plan AS
 WITH sets AS (
  SELECT p.ns,p.uid,cur.child AS current_rs,prior.child AS old_rs,
   coalesce(p.doc->>'$.spec.replicas',1) AS desired,
   p.doc->>'$.metadata.annotations."deployment.kubernetes.io/revision"' AS revision_no,
   coalesce(p.doc->>'$.spec.strategy.rollingUpdate.maxSurge','25%') AS surge,
   coalesce(p.doc->>'$.spec.strategy.rollingUpdate.maxUnavailable','25%') AS unavailable,
   coalesce(prior.doc->>'$.spec.replicas',0) AS previous,
   (SELECT count(*) FROM actual a WHERE a.parent=cur.child AND a.doc->>'$.status.phase'='Running'
    AND EXISTS(SELECT 1 FROM json_each(a.doc,'$.status.conditions')
        WHERE value->>'$.type'='Ready' AND value->>'$.status'='True')) AS ready
  FROM parents p JOIN owned cur ON cur.parent=p.uid AND cur.slot=0
  LEFT JOIN actual prior ON prior.parent=p.uid AND prior.slot=1
  WHERE p.resource='deployments'
 ), limits AS (
  SELECT *,max(0,CASE WHEN substr(surge,-1)='%' THEN (desired*cast(surge AS INT)+99)/100
                  ELSE cast(surge AS INT) END) AS extra,
   max(0,CASE WHEN substr(unavailable,-1)='%' THEN desired*cast(unavailable AS INT)/100
         ELSE cast(unavailable AS INT) END) AS budget
  FROM sets
 ), remaining AS (
  SELECT *,min(previous,max(0,desired-ready-max(budget,extra=0))) AS keep FROM limits
 )
 SELECT ns,uid,current_rs,old_rs,revision_no,keep,min(desired,desired+extra-keep) AS target
 FROM remaining;

-- The native reconciliation pass fills slots after a spec change. Readiness
-- callbacks also advance the rollout, without depending on an API request.
CREATE TEMP VIEW deployment_steps AS SELECT *,0 AS advance FROM deployment_plan WHERE false;
CREATE TEMP TRIGGER deployment_step INSTEAD OF INSERT ON deployment_steps BEGIN
 UPDATE objects SET doc=json_set(doc,'$.spec.replicas',new.target,
   '$.metadata.annotations."deployment.kubernetes.io/revision"',new.revision_no,
   '$.metadata.resourceVersion',cast((SELECT rv FROM revision) AS TEXT))
 WHERE resource='replicasets' AND ns=new.ns AND doc->>'$.metadata.uid'=new.current_rs
 AND (doc->>'$.spec.replicas' IS NOT new.target OR
      doc->>'$.metadata.annotations."deployment.kubernetes.io/revision"' IS NOT new.revision_no);
 UPDATE objects SET doc=json_set(doc,'$.spec.replicas',new.keep,
   '$.metadata.resourceVersion',cast((SELECT rv FROM revision) AS TEXT))
 WHERE resource='replicasets' AND ns=new.ns AND doc->>'$.metadata.uid'=new.old_rs
 AND new.keep>0 AND doc->>'$.spec.replicas'<>new.keep;
 DELETE FROM objects WHERE resource='pods' AND ns=new.ns AND doc->>'$.metadata.uid' IN
   (SELECT child FROM owned WHERE parent=new.old_rs AND slot>=new.keep);
 DELETE FROM owned WHERE parent=new.old_rs AND slot>=new.keep;
 DELETE FROM objects WHERE new.keep=0 AND resource='replicasets' AND ns=new.ns
   AND doc->>'$.metadata.uid'=new.old_rs;
 DELETE FROM owned WHERE new.keep=0 AND child=new.old_rs;
 INSERT INTO owned
 WITH RECURSIVE slots(i) AS (
   SELECT 0 WHERE new.advance AND new.target>0 UNION ALL
   SELECT i+1 FROM slots WHERE i+1<new.target
 )
 SELECT new.ns,new.current_rs,i,uuid_v4(),p.template FROM slots JOIN parents p ON p.uid=new.current_rs
 WHERE NOT EXISTS(SELECT 1 FROM owned WHERE parent=new.current_rs AND slot=i);
 INSERT INTO objects SELECT d.resource,d.ns,d.name,d.doc FROM pod_documents d
 WHERE new.advance AND d.parent=new.current_rs
 AND NOT EXISTS(SELECT 1 FROM objects o WHERE o.resource='pods' AND o.ns=d.ns AND o.name=d.name);
END;

-- Resolve both direct and Deployment ownership from server-created edges.
CREATE TEMP VIEW managed_replicas AS
 WITH children AS (
  SELECT a.parent,a.child,a.doc,a.template FROM actual a WHERE a.resource='pods'
 )
 SELECT * FROM children UNION ALL
 SELECT o.parent,c.child,c.doc,o.template FROM owned o JOIN children c ON c.parent=o.child;
CREATE TEMP VIEW replica_progress AS
 WITH totals AS (
  SELECT p.resource,p.ns,p.name,p.uid,
   -- Only the requested revision contributes to updatedReplicas.
   CASE WHEN p.resource='deployments' THEN coalesce(p.doc->>'$.spec.replicas',1) ELSE p.desired END AS desired,
   coalesce(p.doc->>'$.metadata.generation',1) AS generation,
   count(c.child) AS replicas,p.doc->'$.status' AS previous,
   count(*) FILTER (WHERE c.template=p.template) AS updated,
   count(*) FILTER (WHERE c.doc->>'$.status.phase'='Running'
    AND EXISTS(SELECT 1 FROM json_each(c.doc,'$.status.conditions') cond
       WHERE cond.value->>'$.type'='Ready' AND cond.value->>'$.status'='True')) AS ready
  FROM parents p LEFT JOIN managed_replicas c ON c.parent=p.uid
  WHERE p.resource IN ('daemonsets','deployments','replicasets','replicationcontrollers') GROUP BY p.uid
 )
 SELECT resource,ns,name,uid,CASE WHEN resource='daemonsets' THEN
   json_set(coalesce(previous,'{}'),'$.observedGeneration',generation,
    '$.desiredNumberScheduled',desired,'$.currentNumberScheduled',replicas,
    '$.updatedNumberScheduled',updated,'$.numberMisscheduled',max(replicas-desired,0),
    '$.numberReady',ready,'$.numberAvailable',ready,'$.numberUnavailable',max(desired-ready,0))
 ELSE json_patch(json_object('observedGeneration',generation,
    'replicas',replicas,'readyReplicas',ready,'availableReplicas',ready),
   CASE WHEN resource='deployments' THEN json_object('updatedReplicas',updated,
      'unavailableReplicas',max(desired-ready,0),
      'conditions',json_array(json_object('type','Available','status',iif(ready>=desired,'True','False'),
        'reason',iif(ready>=desired,'MinimumReplicasAvailable','MinimumReplicasUnavailable'))))
   ELSE json_object('fullyLabeledReplicas',replicas) END) END AS status
 FROM totals;

CREATE TEMP TRIGGER replica_change AFTER UPDATE OF doc ON objects WHEN new.resource='pods'
 AND old.doc->'$.status' IS NOT NULL
 AND new.doc->'$.status' IS NOT old.doc->'$.status'
 AND EXISTS(SELECT 1 FROM owned WHERE child=new.doc->>'$.metadata.uid') BEGIN
 INSERT INTO deployment_steps SELECT plan.*,1 FROM deployment_plan plan
 WHERE plan.old_rs IS NOT NULL AND plan.current_rs=(SELECT parent FROM owned WHERE child=new.doc->>'$.metadata.uid')
 AND new.doc->>'$.status.phase'='Running' AND EXISTS(
   SELECT 1 FROM json_each(new.doc,'$.status.conditions') WHERE value->>'$.type'='Ready' AND value->>'$.status'='True');
 UPDATE objects SET doc=json_set(objects.doc,'$.status',json(p.status),
    '$.metadata.resourceVersion',cast(rv AS TEXT))
 FROM replica_progress p CROSS JOIN revision
 WHERE objects.resource=p.resource AND objects.ns=p.ns AND objects.name=p.name
 AND p.ns=new.ns AND objects.doc->'$.status' IS NOT p.status;
END;

-- Node label changes can affect DaemonSets in more than one namespace.
CREATE TEMP VIEW reconciliation_namespaces AS
 SELECT ns FROM operation WHERE resource<>'nodes'
 UNION SELECT ns FROM objects WHERE resource='daemonsets' AND (SELECT resource FROM operation)='nodes';
