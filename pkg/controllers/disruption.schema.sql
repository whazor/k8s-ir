-- Count matching Pods per namespace. A deleting Pod cannot satisfy a
-- disruption budget even while its child processes are still being reaped.
CREATE TEMP VIEW budget_members AS
 SELECT b.ns,b.name AS budget,p.name AS pod,
   p.doc->>'$.metadata.deletionTimestamp' IS NULL
   AND EXISTS(SELECT 1 FROM json_each(p.doc,'$.status.conditions') c
    WHERE c.value->>'$.type'='Ready' AND c.value->>'$.status'='True') AS healthy
 FROM objects b JOIN objects p ON p.resource='pods' AND b.ns=p.ns
 WHERE b.resource='poddisruptionbudgets' AND json_type(b.doc,'$.spec.selector')='object'
 AND NOT EXISTS(SELECT 1 FROM json_each(b.doc,'$.spec.selector.matchLabels') s
   WHERE NOT EXISTS(SELECT 1 FROM json_each(p.doc,'$.metadata.labels') l
     WHERE s.key=l.key AND s.value=l.value));

CREATE TEMP VIEW budget_state AS
 WITH counts AS (
  SELECT b.ns,b.name AS budget,count(m.pod) AS total,coalesce(sum(healthy),0) AS current,
   b.doc->>'$.spec.minAvailable' IS NOT NULL AS minimum,
   coalesce(b.doc->>'$.spec.minAvailable',b.doc->>'$.spec.maxUnavailable',0) AS amount
  FROM objects b LEFT JOIN budget_members m ON m.budget=b.name AND m.ns=b.ns
  WHERE b.resource='poddisruptionbudgets' GROUP BY b.ns,b.name
 ), thresholds AS (
  SELECT *,CASE WHEN substr(amount,-1)='%' THEN (cast(amount AS INTEGER)*total+99)/100
    ELSE cast(amount AS INTEGER) END AS limit_count FROM counts
 ), expected AS (
  SELECT *,iif(minimum,limit_count,max(0,total-limit_count)) AS desired FROM thresholds
 )
 SELECT *,max(0,current-desired) AS allowed FROM expected;

CREATE TEMP VIEW refresh_budgets AS SELECT ns FROM budget_state WHERE false;
CREATE TEMP TRIGGER calculate_budget INSTEAD OF INSERT ON refresh_budgets BEGIN
 UPDATE objects SET doc=json_set(objects.doc,
    '$.status.observedGeneration',objects.doc->>'$.metadata.generation',
    '$.status.currentHealthy',s.current,'$.status.desiredHealthy',s.desired,
    '$.status.expectedPods',s.total,'$.status.disruptionsAllowed',s.allowed,
    '$.status.conditions',json_array(json_object('type','DisruptionAllowed',
       'status',iif(s.allowed>0,'True','False'),'reason',iif(s.allowed>0,'SufficientPods','InsufficientPods'))),
    '$.metadata.resourceVersion',cast(rv AS TEXT))
 FROM budget_state s CROSS JOIN revision WHERE s.ns=new.ns AND objects.resource='poddisruptionbudgets'
 AND objects.ns=s.ns AND objects.name=s.budget AND
 (objects.doc->>'$.status.observedGeneration' IS NOT objects.doc->>'$.metadata.generation'
 OR objects.doc->>'$.status.expectedPods' IS NOT s.total OR objects.doc->>'$.status.currentHealthy' IS NOT s.current);
END;
CREATE TEMP TRIGGER budget_pod_update AFTER UPDATE OF doc ON objects
 WHEN new.resource='pods' AND EXISTS(SELECT 1 FROM objects WHERE resource='poddisruptionbudgets' AND ns=new.ns) BEGIN
 INSERT INTO refresh_budgets VALUES(new.ns);
END;
CREATE TEMP TRIGGER budget_pod_delete AFTER DELETE ON objects
 WHEN old.resource='pods' AND EXISTS(SELECT 1 FROM objects WHERE resource='poddisruptionbudgets' AND ns=old.ns) BEGIN
 INSERT INTO refresh_budgets VALUES(old.ns);
END;
