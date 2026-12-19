-- Render only the selected objects, preserving list order and the watch cursor.
WITH pods AS (
 SELECT key AS position,value AS doc FROM json_each(?1,'$.items')
 UNION ALL SELECT 0,?1 WHERE ?1->>'$.kind'='Pod'
), counts AS (
 SELECT position,doc,
   max(0,unixepoch()-unixepoch(doc->>'$.metadata.creationTimestamp')) AS seconds,
   (SELECT count(*) FROM json_each(doc,'$.status.containerStatuses') WHERE value->>'$.ready') AS ready,
   coalesce(json_array_length(doc,'$.spec.containers'),0) AS total,
   (SELECT coalesce(sum(value->>'$.restartCount'),0) FROM json_each(doc,'$.status.containerStatuses')) +
   (SELECT coalesce(sum(value->>'$.restartCount'),0) FROM json_each(doc,'$.status.initContainerStatuses')) AS restarts,
   (SELECT value->>'$.state.waiting.reason' FROM json_each(doc,'$.status.containerStatuses')
    WHERE value->>'$.state.waiting.reason' IS NOT NULL LIMIT 1) AS waiting,
   (SELECT 'Init:'||coalesce(value->>'$.state.terminated.reason',value->>'$.state.waiting.reason',
            key||'/'||json_array_length(doc,'$.spec.initContainers'))
    FROM json_each(doc,'$.status.initContainerStatuses')
    WHERE value->>'$.state.terminated.exitCode' IS NOT 0 LIMIT 1) AS initializing
 FROM pods
), rows AS (
 SELECT position,json_object('cells',json_array(doc->>'$.metadata.name',ready||'/'||total,
   CASE WHEN doc->>'$.metadata.deletionTimestamp' IS NOT NULL THEN 'Terminating'
        WHEN initializing IS NOT NULL THEN initializing
        WHEN doc->>'$.status.phase'='Succeeded' THEN 'Completed'
        WHEN doc->>'$.status.phase'='Failed' THEN coalesce(doc->>'$.status.reason','Error')
        ELSE coalesce(waiting,doc->>'$.status.reason',doc->>'$.status.phase','Pending') END,
   restarts,CASE WHEN seconds IS NULL THEN '<unknown>' WHEN seconds<60 THEN seconds||'s'
     WHEN seconds<3600 THEN seconds/60||'m' WHEN seconds<86400 THEN seconds/3600||'h'
     ELSE seconds/86400||'d' END,
   coalesce(doc->>'$.status.podIP','<none>'),coalesce(doc->>'$.spec.nodeName','<none>')),
   'object',json(doc)) AS row FROM counts
)
SELECT json_object('apiVersion','meta.k8s.io/v1','kind','Table',
 'metadata',json_object('resourceVersion',?1->>'$.metadata.resourceVersion'),
 'columnDefinitions',json('[
  {"name":"Name","type":"string","format":"name"},
  {"name":"Ready","type":"string"},
  {"name":"Status","type":"string"},
  {"name":"Restarts","type":"integer"},
  {"name":"Age","type":"string"},
  {"name":"IP","type":"string","priority":1},
  {"name":"Node","type":"string","priority":1}]'),
 'rows',json_group_array(json(row) ORDER BY position)) FROM rows;
