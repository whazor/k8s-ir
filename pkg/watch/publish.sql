-- A new watch without a positive starting revision sees current matches once.
SELECT s.id,json_object('type','ADDED','object',json(CASE WHEN s.print_pods THEN pod_table(o.doc) WHEN s.metadata_only THEN
 json_object('apiVersion','meta.k8s.io/v1','kind','PartialObjectMetadata','metadata',json(o.doc->'$.metadata')) ELSE o.doc END))||char(10)
 FROM streams s JOIN objects o ON o.resource=s.resource
 WHERE s.cursor IS NULL AND (s.ns='' OR o.ns=s.ns) AND (s.wanted IS NULL OR s.wanted=o.name)
 AND (s.key IS NULL OR NOT EXISTS(
     SELECT 1 FROM json_each(s.requirements) term WHERE NOT EXISTS(
       SELECT 1 FROM json_each(o.doc,'$.metadata.labels') l
       WHERE l.key=term.value->>'$.name' AND (term.value->>'$.choices' IS NULL
          OR instr(','||(term.value->>'$.choices')||',',','||l.value||',')))));
-- End the initial WatchList even when no objects matched the selector.
SELECT id,json_object('type','BOOKMARK','object',json(bookmark))||char(10)
 FROM streams WHERE cursor IS NULL AND bookmark IS NOT NULL;
SELECT * FROM notifications;
UPDATE streams SET bookmark=NULL,cursor=(SELECT rv FROM revision);
