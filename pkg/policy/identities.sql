SELECT DISTINCT t.slot,p.ns,p.doc,n.doc->'$.metadata.labels',
 (SELECT json_group_array(m.service) FROM service_members m
   WHERE m.slot=t.slot AND m.ns=p.ns AND (m.ready OR m.publish_unready))
 FROM tasks t JOIN objects p ON p.resource='pods' AND t.uid=p.doc->>'$.metadata.uid'
 JOIN objects n ON n.resource='namespaces' AND n.name=p.ns
 WHERE t.slot BETWEEN 2 AND 254 AND t.pid>0 AND t.exit_code IS NULL;
