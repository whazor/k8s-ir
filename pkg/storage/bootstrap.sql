-- Only the resource store and its revision survive a process. Keep a single
-- writer for the lifetime of this cluster. PIDs and clients are process-local.
PRAGMA locking_mode=EXCLUSIVE;
PRAGMA temp_store=MEMORY;
BEGIN EXCLUSIVE;
CREATE TABLE IF NOT EXISTS objects(resource, ns, name, doc, PRIMARY KEY(resource,ns,name));
CREATE TABLE IF NOT EXISTS revision(rv INTEGER);
CREATE TEMP TABLE bootstrap AS SELECT NOT EXISTS(SELECT 1 FROM revision) AS fresh;
INSERT INTO revision SELECT 1 FROM bootstrap WHERE fresh;
CREATE TEMP TABLE history_floor AS SELECT rv AS floor FROM revision;

-- Never replay a previously launched process or signal a stale PID.
UPDATE revision SET rv=rv+1 WHERE EXISTS(
 SELECT 1 FROM objects WHERE resource='pods' AND (doc->>'$.status.reason'='ContainerCreating' OR doc->>'$.status.phase'='Running'));
UPDATE objects SET doc=json_set(doc,'$.status',json('{"phase":"Failed","reason":"NodeRestart"}'),
 '$.metadata.resourceVersion',cast((SELECT rv FROM revision) AS TEXT))
 WHERE resource='pods' AND (doc->>'$.status.reason'='ContainerCreating' OR doc->>'$.status.phase'='Running');

-- Record local capacity before installing the workload triggers. The
-- bootstrap and controller schemas commit as a single transaction.
INSERT OR IGNORE INTO objects VALUES
 ('nodes','','local','{"kind":"Node","apiVersion":"v1","metadata":{"name":"local","uid":"local","resourceVersion":"1","labels":{"kubernetes.io/hostname":"local","kubernetes.io/os":"linux","kubernetes.io/arch":"@ARCH@"}},"status":{"conditions":[{"type":"Ready","status":"True"}],"addresses":[{"type":"InternalIP","address":"127.0.0.1"}],"nodeInfo":{"architecture":"@ARCH@","operatingSystem":"linux","kubeletVersion":"v1.34.1-ir"}}}');
