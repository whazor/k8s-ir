UPDATE objects SET doc=json_set(objects.doc,'$.status',json(j.status),
   '$.metadata.resourceVersion',cast(rv AS TEXT))
 FROM job_progress j CROSS JOIN revision WHERE objects.resource='jobs'
 AND objects.name=j.name AND objects.ns=j.ns AND j.ns=(SELECT ns FROM operation) AND objects.doc->'$.status' IS NOT j.status;
