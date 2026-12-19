UPDATE objects SET doc=json_set(objects.doc,'$.spec.replicas',coalesce(d.source->>'$.spec.replicas',1),
   '$.metadata.resourceVersion',cast(rv AS TEXT))
 FROM (SELECT uid,doc AS source FROM parents WHERE resource='deployments') d
 JOIN owned a ON a.parent=d.uid CROSS JOIN revision
 WHERE objects.resource='replicasets' AND objects.ns=(SELECT ns FROM operation) AND objects.doc->>'$.metadata.uid'=a.child
 AND objects.doc->>'$.spec.replicas' IS NOT coalesce(d.source->>'$.spec.replicas',1);
