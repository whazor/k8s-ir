-- Keep immutable template patches with the controller that created them.
CREATE TEMP VIEW daemon_history AS
 SELECT ns,name,doc,doc->>'$.metadata.ownerReferences[0].uid' AS parent
 FROM objects WHERE resource='controllerrevisions'
 AND doc->>'$.metadata.ownerReferences[0].kind'='DaemonSet';

CREATE TEMP TRIGGER drop_daemon_history AFTER DELETE ON objects WHEN old.resource='daemonsets' BEGIN
 DELETE FROM objects WHERE resource='controllerrevisions' AND ns=old.ns
 AND name IN (SELECT name FROM daemon_history WHERE ns=old.ns AND parent=old.doc->>'$.metadata.uid');
END;

CREATE TEMP VIEW daemon_snapshot AS
 WITH source AS (
  SELECT p.*,printf('%08x',template_hash(p.template)&4294967295) AS hash,
   coalesce((SELECT max(h.doc->>'$.revision') FROM daemon_history h
     WHERE h.ns=p.ns AND h.parent=p.uid),0)+1 AS number
  FROM parents p JOIN operation a USING(resource,ns,name)
  WHERE p.resource='daemonsets' AND a.method IN (2,8,256) AND a.code<300
   AND (SELECT sub FROM route) IS NULL AND p.template IS NOT a.prior->'$.spec.template'
 )
 SELECT ns,substr(name,1,54)||'-'||hash AS revision_name,
 json_object('apiVersion','apps/v1','kind','ControllerRevision','revision',number,
   'metadata',json_object('name',substr(name,1,54)||'-'||hash,
    'uid',uuid_v4(),'namespace',ns,'resourceVersion',cast(rv AS TEXT),
    'creationTimestamp',strftime('%FT%TZ','now'),'ownerReferences',json(refs),
    'labels',json_set(coalesce(template->'$.metadata.labels','{}'),'$."controller-revision-hash"',hash)),
   'data',json(sorted_json(json_object('spec',json_object('template',
     json_set(template,'$."$patch"','replace')))))) AS history
 FROM source CROSS JOIN revision;
