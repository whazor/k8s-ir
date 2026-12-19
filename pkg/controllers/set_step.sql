BEGIN;
DELETE FROM set_plan;
INSERT INTO set_plan SELECT * FROM next_ordinal;
UPDATE revision SET rv=rv+1 WHERE EXISTS(SELECT 1 FROM set_plan) OR EXISTS(
 SELECT 1 FROM sets s JOIN set_progress p USING(uid) WHERE s.doc->'$.status' IS NOT p.status);
DELETE FROM objects WHERE resource='pods' AND doc->>'$.metadata.uid' IN (SELECT child FROM set_plan WHERE remove);
INSERT INTO ordinals SELECT parent,idx,child FROM set_plan WHERE NOT remove;
INSERT INTO objects
 SELECT 'pods',s.ns,s.name||'-'||a.idx,
  json_set(s.doc->'$.spec.template','$.kind','Pod','$.apiVersion','v1',
   '$.metadata.name',s.name||'-'||a.idx,'$.metadata.namespace',s.ns,'$.metadata.uid',a.child,
   '$.metadata.labels."apps.kubernetes.io/pod-index"',cast(a.idx AS TEXT),
   '$.metadata.labels."statefulset.kubernetes.io/pod-name"',s.name||'-'||a.idx,
   '$.metadata.labels."controller-revision-hash"',s.hash,
   '$.metadata.ownerReferences',json_array(json_object('apiVersion','apps/v1','kind','StatefulSet',
     'name',s.name,'uid',s.uid,'controller',json('true'))),
   '$.metadata.resourceVersion',cast(rv AS TEXT),'$.metadata.creationTimestamp',strftime('%FT%TZ','now'),
   '$.spec.hostname',s.name||'-'||a.idx,'$.spec.subdomain',s.doc->>'$.spec.serviceName')
 FROM sets s JOIN set_plan a ON a.parent=s.uid CROSS JOIN revision WHERE NOT a.remove;
UPDATE objects SET doc=json_set(doc,'$.status',json(p.status),'$.metadata.resourceVersion',cast(rv AS TEXT))
 FROM set_progress p CROSS JOIN revision WHERE resource='statefulsets'
 AND doc->>'$.metadata.uid'=p.uid AND doc->'$.status' IS NOT p.status;
COMMIT;
