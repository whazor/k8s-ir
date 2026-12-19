CREATE TEMP TABLE changes(seq INTEGER PRIMARY KEY,rv,resource,ns,name,before,after);
CREATE INDEX versions ON changes(rv);
-- Pods become visible only after the scheduler assigns a node and status.
CREATE TEMP TRIGGER added AFTER INSERT ON objects WHEN new.resource<>'pods' AND new.resource IN watchable BEGIN
 INSERT INTO changes(rv,resource,ns,name,after) SELECT rv,new.resource,new.ns,new.name,new.doc FROM revision;
END;
CREATE TEMP TRIGGER modified AFTER UPDATE ON objects WHEN new.resource IN watchable BEGIN
 INSERT INTO changes(rv,resource,ns,name,before,after) SELECT rv,new.resource,new.ns,new.name,
   CASE WHEN new.resource='pods' AND new.doc->>'$.metadata.resourceVersion'=old.doc->>'$.metadata.resourceVersion'
        THEN NULL ELSE old.doc END,new.doc FROM revision;
END;
CREATE TEMP TRIGGER removed AFTER DELETE ON objects WHEN old.resource IN watchable BEGIN
 INSERT INTO changes(rv,resource,ns,name,before) SELECT rv,old.resource,old.ns,old.name,
  iif(old.resource='pods',json_set(old.doc,'$.metadata.deletionTimestamp',strftime('%FT%TZ','now')),old.doc) FROM revision;
END;
CREATE TEMP TRIGGER compact AFTER INSERT ON changes BEGIN
 DELETE FROM changes WHERE seq<=new.seq-512;
END;
CREATE TEMP TABLE streams(id INTEGER PRIMARY KEY,resource,ns,wanted,key,requirements,cursor,metadata_only,print_pods,bookmark);
CREATE TEMP VIEW notifications AS
 WITH matches AS (
 SELECT s.id,s.metadata_only,s.print_pods,c.seq,c.rv,c.before,c.after,
   before IS NOT NULL AND (s.key IS NULL OR NOT EXISTS(
     SELECT 1 FROM json_each(s.requirements) term WHERE NOT EXISTS(
       SELECT 1 FROM json_each(before,'$.metadata.labels') l
       WHERE l.key=term.value->>'$.name' AND (term.value->>'$.choices' IS NULL
          OR instr(','||(term.value->>'$.choices')||',',','||l.value||','))))) AS was,
   after IS NOT NULL AND (s.key IS NULL OR NOT EXISTS(
     SELECT 1 FROM json_each(s.requirements) term WHERE NOT EXISTS(
       SELECT 1 FROM json_each(after,'$.metadata.labels') l
       WHERE l.key=term.value->>'$.name' AND (term.value->>'$.choices' IS NULL
          OR instr(','||(term.value->>'$.choices')||',',','||l.value||','))))) AS now
 FROM streams s CROSS JOIN changes c
 WHERE c.resource=s.resource AND c.rv>s.cursor AND (s.ns='' OR s.ns=c.ns) AND (s.wanted IS NULL OR s.wanted=c.name)
 )
 , events AS (
 SELECT id,seq,metadata_only,print_pods,CASE WHEN NOT now THEN 'DELETED' WHEN was THEN 'MODIFIED' ELSE 'ADDED' END AS event,
   iif(now,after,json_set(before,'$.metadata.resourceVersion',cast(rv AS TEXT))) AS doc
 FROM matches WHERE was OR now
 )
 SELECT id,json_object('type',event,'object',json(CASE WHEN print_pods THEN pod_table(doc) WHEN metadata_only THEN
   json_object('apiVersion','meta.k8s.io/v1','kind','PartialObjectMetadata','metadata',json(doc->'$.metadata')) ELSE doc END))||char(10)
 FROM events ORDER BY seq;
