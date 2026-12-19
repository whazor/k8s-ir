UPDATE objects SET doc=json_set(objects.doc,'$.status',json(p.status),
   '$.metadata.resourceVersion',cast(rv AS TEXT))
 FROM replica_progress p CROSS JOIN revision
 WHERE objects.resource=p.resource AND objects.ns=p.ns AND objects.name=p.name
 AND p.ns IN (SELECT ns FROM reconciliation_namespaces) AND objects.doc->'$.status' IS NOT p.status;
