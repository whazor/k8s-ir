-- A StatefulSet owns one stable name per ordinal, but every replacement
-- has a fresh UID. Keep server-created edges separate from user labels.
CREATE TABLE IF NOT EXISTS ordinals(parent,idx,child UNIQUE,PRIMARY KEY(parent,idx));
CREATE TEMP VIEW sets AS
 SELECT ns,name,doc,doc->>'$.metadata.uid' AS uid,coalesce(doc->>'$.spec.replicas',1) AS desired,
  coalesce(doc->>'$.spec.ordinals.start',0) AS first,
  doc->>'$.spec.podManagementPolicy' IS 'Parallel' AS parallel,
  name||'-'||template_hash(doc->'$.spec.template') AS hash
 FROM objects WHERE resource='statefulsets';
CREATE TEMP VIEW set_progress AS
 WITH counts AS (
  SELECT s.uid,count(p.name) AS replicas,
   count(*) FILTER(WHERE EXISTS(SELECT 1 FROM json_each(p.doc,'$.status.conditions') c
      WHERE c.value->>'$.type'='Ready' AND c.value->>'$.status'='True')) AS ready,
   count(*) FILTER(WHERE p.doc->>'$.metadata.labels."controller-revision-hash"'=s.hash) AS current
  FROM sets s LEFT JOIN ordinals o ON o.parent=s.uid
  LEFT JOIN objects p ON p.resource='pods' AND p.ns=s.ns AND p.name=s.name||'-'||o.idx AND p.doc->>'$.metadata.uid'=o.child
  GROUP BY s.uid
 )
 SELECT uid,replicas,ready,json_object('replicas',replicas,'readyReplicas',ready,'availableReplicas',ready,
  'currentReplicas',current,'updatedReplicas',current,'currentRevision',hash,'updateRevision',hash,
  'observedGeneration',coalesce(doc->>'$.metadata.generation',1)) AS status FROM counts JOIN sets USING(uid);

CREATE TEMP TABLE set_plan(parent PRIMARY KEY,idx,remove,child);
CREATE TEMP VIEW next_ordinal AS
 WITH RECURSIVE slots(uid,idx,stop) AS (
  SELECT uid,first,first+desired FROM sets WHERE desired>0
  UNION ALL SELECT uid,idx+1,stop FROM slots WHERE idx+1<stop
 ), gaps AS (
  SELECT s.uid,min(s.idx) AS idx FROM slots s LEFT JOIN ordinals o ON o.parent=s.uid AND o.idx=s.idx
   WHERE o.parent IS NULL GROUP BY s.uid
 ), excess AS (
  SELECT uid,max(idx) AS idx FROM sets JOIN ordinals ON parent=uid
  WHERE idx>=first+desired OR idx<first GROUP BY uid
 )
 SELECT s.uid AS parent,coalesce(e.idx,g.idx) AS idx,e.idx IS NOT NULL AS remove,
  coalesce(o.child,uuid_v4()) AS child
 FROM sets s JOIN set_progress t USING(uid) LEFT JOIN gaps g USING(uid) LEFT JOIN excess e USING(uid)
 LEFT JOIN ordinals o ON o.parent=s.uid AND o.idx=e.idx
 WHERE (s.parallel OR t.ready=t.replicas) AND (e.idx IS NOT NULL OR g.idx IS NOT NULL)
 AND (e.idx IS NOT NULL OR NOT EXISTS(SELECT 1 FROM objects p
   WHERE p.resource='pods' AND p.ns=s.ns AND p.name=s.name||'-'||g.idx));

CREATE TEMP TRIGGER set_create AFTER INSERT ON objects WHEN new.resource='statefulsets' BEGIN
 SELECT schedule_sets();
END;
CREATE TEMP TRIGGER set_edit AFTER UPDATE OF doc ON objects
 WHEN (new.resource='statefulsets' AND old.doc->'$.spec' IS NOT new.doc->'$.spec')
   OR (new.resource='pods' AND new.doc->>'$.metadata.uid' IN (SELECT child FROM ordinals)) BEGIN
 SELECT schedule_sets();
END;
CREATE TEMP TRIGGER set_drop AFTER DELETE ON objects WHEN old.resource='statefulsets' BEGIN
 DELETE FROM objects WHERE resource='pods' AND ns=old.ns AND doc->>'$.metadata.uid' IN
  (SELECT child FROM ordinals WHERE parent=old.doc->>'$.metadata.uid');
 DELETE FROM ordinals WHERE parent=old.doc->>'$.metadata.uid';
END;
CREATE TEMP TRIGGER ordinal_drop AFTER DELETE ON objects WHEN old.resource='pods'
 AND old.doc->>'$.metadata.uid' IN (SELECT child FROM ordinals) BEGIN
 DELETE FROM ordinals WHERE child=old.doc->>'$.metadata.uid';
 SELECT schedule_sets();
END;
