INSERT INTO objects
WITH rollout AS MATERIALIZED (
 SELECT p.*,a.child,printf('%08x',template_hash(p.template)&4294967295) AS hash
 FROM parents p JOIN owned a ON a.parent=p.uid WHERE p.uid=?1 AND a.slot=?2
)
SELECT 'replicasets',ns,substr(name,1,54)||'-'||hash,
 json_object('kind','ReplicaSet','apiVersion','apps/v1',
   'metadata',json_object('name',substr(name,1,54)||'-'||hash,
     'namespace',ns,'uid',child,'ownerReferences',json(refs),
     'annotations',json_object('deployment.kubernetes.io/revision',doc->>'$.metadata.annotations."deployment.kubernetes.io/revision"'),
     'labels',json_set(coalesce(template->'$.metadata.labels','{}'),'$."pod-template-hash"',hash),
     'generation',1,'resourceVersion',cast(rv AS TEXT),'creationTimestamp',strftime('%FT%TZ','now')),
   'spec',json_object('replicas',coalesce(doc->>'$.spec.replicas',1),
     'selector',json_set(coalesce(doc->'$.spec.selector','{}'),'$.matchLabels."pod-template-hash"',hash),
     'template',json_set(template,'$.metadata.labels."pod-template-hash"',hash)))
 FROM rollout CROSS JOIN revision;
