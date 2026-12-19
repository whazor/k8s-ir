-- Extended resources are integer slots. Account for each container's
-- request, falling back to its limit when no explicit request was made.
CREATE TEMP VIEW extended_requests AS
 SELECT p.doc->>'$.metadata.uid' AS uid,r.key AS resource,
   sum(cast(r.value AS INTEGER)) AS amount,
   coalesce(p.doc->>'$.spec.priority',0) AS priority,
   p.doc->>'$.metadata.creationTimestamp' AS created,
   p.doc->>'$.spec.nodeName' AS node
 FROM objects p JOIN json_each(p.doc,'$.spec.containers') c
 JOIN json_each(json_patch(coalesce(c.value->'$.resources.limits','{}'),
                          coalesce(c.value->'$.resources.requests','{}'))) r
 WHERE p.resource='pods' AND instr(r.key,'/')>0 AND p.doc->>'$.metadata.deletionTimestamp' IS NULL
 AND coalesce(p.doc->>'$.status.phase','') NOT IN ('Succeeded','Failed')
 GROUP BY p.doc->>'$.metadata.uid',r.key;
CREATE TEMP TABLE placement(uid PRIMARY KEY,priority,preempt);
CREATE TEMP TABLE shortfall(resource PRIMARY KEY,needed);
CREATE TEMP TABLE victims(uid PRIMARY KEY);
CREATE TEMP TABLE blocked(uid PRIMARY KEY);
CREATE TEMP VIEW shortages AS
 SELECT req.resource,req.amount+coalesce((SELECT sum(a.amount) FROM extended_requests a
   WHERE a.resource=req.resource AND a.node='local' AND a.uid<>req.uid),0)
   -coalesce((SELECT cast(cap.value AS INTEGER) FROM objects n,json_each(n.doc,'$.status.allocatable') cap
       WHERE n.resource='nodes' AND n.name='local' AND cap.key=req.resource),0) AS needed
 FROM placement p JOIN extended_requests req USING(uid);

-- Select the lowest priority, newest victims first. Never evict anything
-- when removing every eligible victim would still leave a resource short.
CREATE TEMP VIEW candidates AS
 SELECT r.uid,r.resource,r.amount,s.needed,
  sum(r.amount) OVER(PARTITION BY r.resource ORDER BY r.priority,r.created DESC,r.uid) AS reclaimed
 FROM shortfall s JOIN extended_requests r USING(resource) CROSS JOIN placement p
 WHERE r.node='local' AND p.preempt AND r.priority<p.priority AND r.uid<>p.uid;

CREATE TEMP TRIGGER place AFTER INSERT ON placement BEGIN
 INSERT INTO shortfall SELECT resource,needed FROM shortages WHERE needed>0;
 INSERT INTO blocked SELECT new.uid WHERE EXISTS(
  SELECT 1 FROM shortfall s WHERE s.needed>coalesce(
   (SELECT max(reclaimed) FROM candidates c WHERE c.resource=s.resource),0));
 INSERT INTO victims SELECT DISTINCT uid FROM candidates
  WHERE reclaimed-amount<needed AND NOT EXISTS(SELECT 1 FROM blocked WHERE uid=new.uid);
 UPDATE objects SET doc=json_set(doc,
    '$.metadata.deletionTimestamp',strftime('%FT%TZ','now'),
    '$.metadata.resourceVersion',cast((SELECT rv FROM revision) AS TEXT),
    '$.status.conditions',json_insert(coalesce(doc->'$.status.conditions','[]'),'$[#]',
      json_object('type','DisruptionTarget','status','True','reason','PreemptionByScheduler',
        'lastTransitionTime',strftime('%FT%TZ','now'))))
  WHERE resource='pods' AND doc->>'$.metadata.uid' IN victims;
 SELECT stop(pid) FROM tasks WHERE uid IN victims AND exit_code IS NULL;
 DELETE FROM objects WHERE resource='pods' AND doc->>'$.metadata.uid' IN victims
    AND coalesce(json_array_length(doc,'$.metadata.finalizers'),0)=0;
 DELETE FROM victims;
 DELETE FROM shortfall;
END;
