BEGIN;
DELETE FROM output;
DELETE FROM operation;
DELETE FROM review;
-- Authorize the URL resource first. Persist custom objects under their
-- group-qualified name so identical plurals cannot shadow built-in kinds.
UPDATE route SET resource=CASE WHEN instr(resource,'.') THEN NULL ELSE
 coalesce((SELECT resource FROM custom_versions c WHERE c.plural=route.resource AND c.version=route.ver),resource) END
 WHERE instr(ver,'/');
-- write-only
-- JSON apply requests use merge semantics for existing objects. A missing
-- object is created only when the URL and metadata agree.
UPDATE route SET method=2,item=NULL
 WHERE method=256 AND media='application/apply-patch+yaml' AND sub IS NULL
 AND item=payload->>'$.metadata.name' AND instr(query,'fieldManager=')
 AND NOT EXISTS(SELECT 1 FROM objects o WHERE o.resource=route.resource AND o.ns=route.ns AND o.name=route.item);
-- The route has already been authorized as create on pods/eviction.
-- Only translate to deletion after checking all matching budgets.
INSERT INTO output SELECT 429,json_object('kind','Status','apiVersion','v1','status','Failure',
 'reason','TooManyRequests','code',429,'message','Eviction would violate the disruption budget.',
 'details',json_object('causes',json_array(json_object('reason','DisruptionBudget')),'retryAfterSeconds',1))
 FROM route r WHERE sub='eviction' AND method=2 AND ver='v1'
 AND EXISTS(SELECT 1 FROM budget_members m JOIN budget_state s USING(ns,budget)
  WHERE m.ns=r.ns AND m.pod=r.item AND s.allowed<=0 AND m.healthy);
UPDATE route SET method=16,sub=NULL WHERE sub='eviction' AND method=2 AND item IS NOT NULL AND ver='v1';
DELETE FROM patch_input;
INSERT INTO patch_input SELECT iif(instr(r.resource,'.'),json_set(doc,'$.apiVersion',r.ver),doc),payload
 FROM route r JOIN objects o
 ON o.resource=r.resource AND o.ns=r.ns AND o.name=r.item
 WHERE method=256 AND json_type(payload)='array';
UPDATE route SET payload=(SELECT doc FROM patched),method=8 WHERE EXISTS(SELECT 1 FROM patch_input);
DELETE FROM patch_input;
-- end-write
INSERT INTO discovery_cache SELECT path,(SELECT response FROM aggregated_documents a WHERE a.path=r.path)
 FROM route r WHERE method=1 AND aggregated AND path NOT IN (SELECT path FROM discovery_cache);
INSERT INTO output SELECT -4,response FROM route JOIN discovery_cache USING(path) WHERE method=1 AND aggregated;
INSERT INTO output SELECT 200,response FROM route JOIN endpoints USING(path) WHERE method=1 AND NOT aggregated;

-- Access reviews are create-only RPCs. Resolve them before admission,
-- persistence and watch publication, particularly for submitted tokens.
INSERT INTO output SELECT 405,'{"kind":"Status","apiVersion":"v1","status":"Failure","reason":"MethodNotAllowed","code":405}'
 FROM route WHERE ((resource='tokenreviews' AND ver='authentication.k8s.io/v1')
 OR (resource='selfsubjectaccessreviews' AND ver='authorization.k8s.io/v1'))
 AND (method<>2 OR ns<>'' OR item IS NOT NULL);
-- write-only
INSERT INTO output SELECT 201,json_object('apiVersion',ver,'kind','TokenReview','status',
 json(CASE WHEN principal IS NULL THEN '{"authenticated":false}'
 ELSE json_object('authenticated',json('true'),'user',json_object('username',principal)) END))
 FROM route LEFT JOIN tokens ON token=payload->>'$.spec.token'
 WHERE path='/apis/authentication.k8s.io/v1/tokenreviews' AND method=2;
INSERT INTO output SELECT 201,json_object('apiVersion',ver,'kind','SelfSubjectAccessReview','spec',json(payload->'$.spec'),
 'status',json_object('allowed',json(iif(coalesce((SELECT allowed FROM access_result),1),'true','false'))))
 FROM route WHERE path='/apis/authorization.k8s.io/v1/selfsubjectaccessreviews' AND method=2;
-- end-write
INSERT INTO operation
WITH target AS MATERIALIZED (
 SELECT r.*, t.kind,t.version,t.scoped,t.writable,
 CASE WHEN method=2 AND sub IS NULL THEN coalesce(nullif(payload->>'$.metadata.name',''),
      (payload->>'$.metadata.generateName')||lower(hex(randomblob(4)))) ELSE item END AS name
 FROM route r LEFT JOIN types t ON t.resource=r.resource AND t.version=r.ver
 WHERE NOT EXISTS(SELECT 1 FROM output)
)
SELECT method,resource,ns,name,kind,version,payload,doc,
 CASE
 WHEN instr(query,'dryRun=') AND (method NOT IN(2,8,256) OR NOT instr('&'||query||'&','&dryRun=All&')) THEN 400
 WHEN method=256 AND media='application/apply-patch+yaml' AND
  (item IS NOT payload->>'$.metadata.name' OR coalesce(payload->>'$.metadata.namespace',ns)<>ns
   OR NOT instr(query,'fieldManager=')) THEN 400
 WHEN sub='status' AND instr(resource,'.') AND NOT EXISTS(
   SELECT 1 FROM custom_versions c WHERE c.resource=target.resource AND c.version=target.version AND c.has_status) THEN 404
 WHEN sub='status' AND instr(resource,'.')=0 AND resource NOT IN
 (SELECT resource FROM status_resources) THEN 404
 WHEN kind IS NULL OR (ns<>'' AND NOT scoped) THEN 404
 WHEN ns<>'' AND NOT EXISTS(SELECT 1 FROM objects WHERE resource='namespaces' AND name=target.ns) THEN 404
 WHEN sub='attach' AND method IN(1,2) THEN iif(doc IS NULL,404,200)
 WHEN sub IS NOT NULL AND method NOT IN(1,8,256) THEN 405
 WHEN sub='eviction' THEN 405
 WHEN sub IN ('exec','log','proxy') AND method<>1 THEN 405
 WHEN sub='proxy' AND NOT EXISTS(SELECT 1 FROM tasks WHERE uid=doc->>'$.metadata.uid'
    AND slot IS NOT NULL AND running AND exit_code IS NULL) THEN 404
 WHEN sub='exec' AND NOT EXISTS(SELECT 1 FROM requested_log WHERE running AND exit_code IS NULL) THEN 404
 WHEN sub='log' AND (doc IS NULL OR NOT EXISTS(SELECT 1 FROM requested_log)) THEN 404
 WHEN resource IN('configmaps','secrets') AND method IN(2,8,256) AND EXISTS(
   SELECT 1 FROM json_each(payload,'$.data') WHERE length(key) NOT BETWEEN 1 AND 253 OR key GLOB '*[^a-zA-Z0-9._-]*') THEN 422
 WHEN method<>1 AND NOT writable AND sub IS NOT 'status' AND NOT (resource='nodes' AND method IN (8,256)) THEN 405
 WHEN resource='runtimeclasses' AND method=2 AND (json_type(payload,'$.handler') IS NOT 'text'
   OR length(payload->>'$.handler') NOT BETWEEN 1 AND 63 OR payload->>'$.handler' GLOB '*[^a-z0-9-]*') THEN 422
 WHEN resource='runtimeclasses' AND method IN (8,256) AND doc IS NOT NULL AND
   iif(method=256,json_patch(doc,payload),payload)->>'$.handler' IS NOT doc->>'$.handler' THEN 422
 WHEN resource='pods' AND method=2 AND payload->>'$.spec.runtimeClassName' IS NOT NULL
   AND NOT EXISTS(SELECT 1 FROM objects rc WHERE rc.resource='runtimeclasses'
     AND rc.name=payload->>'$.spec.runtimeClassName') THEN 403
 WHEN resource='priorityclasses' AND method=2 AND (json_type(payload,'$.value') IS NOT 'integer'
    OR payload->>'$.value' NOT BETWEEN -2147483648 AND 1000000000 OR name GLOB 'system-*') THEN 422
 WHEN resource='priorityclasses' AND method IN(8,256) AND doc IS NOT NULL AND
   (iif(method=256,json_patch(doc,payload),payload)->>'$.value' IS NOT doc->>'$.value'
    OR iif(method=256,json_patch(doc,payload),payload)->>'$.preemptionPolicy' IS NOT doc->>'$.preemptionPolicy') THEN 422
 WHEN scoped AND ns='' AND (method<>1 OR item IS NOT NULL) THEN 405
 WHEN (method=2 AND item IS NOT NULL) OR (method NOT IN(1,2) AND item IS NULL AND NOT (method=16 AND (resource IN ('serviceaccounts','poddisruptionbudgets') OR
 (resource='certificatesigningrequests' AND instr(query,'fieldSelector=')) OR (resource IN ('persistentvolumes','persistentvolumeclaims','storageclasses','csinodes','csidrivers','csistoragecapacities','volumeattachments','controllerrevisions','deployments','replicasets','replicationcontrollers','daemonsets','flowschemas','prioritylevelconfigurations','statefulsets',
 'customresourcedefinitions','leases','secrets','configmaps','podtemplates','pods','jobs','events','runtimeclasses','ingressclasses','ingresses','certificatesigningrequests','services','endpoints','endpointslices','mutatingwebhookconfigurations','validatingwebhookconfigurations') AND instr(query,'labelSelector='))))) THEN 405
 WHEN method IN(2,8,256) AND (payload IS NULL OR json_type(payload)<>'object') THEN 400
 WHEN method IN(2,8,256) AND json_type(payload,'$.metadata') IS NOT NULL
    AND json_type(payload,'$.metadata')<>'object' THEN 422
 WHEN sub='scale' AND method IN(8,256) AND json_type(payload,'$.spec.replicas') IS NOT 'integer' THEN 422
 WHEN method IN(2,8) AND sub IS NOT 'scale' AND (coalesce(payload->>'$.kind',kind)<>kind OR
    coalesce(payload->>'$.apiVersion',version)<>version OR
    coalesce(payload->>'$.metadata.namespace',ns)<>ns OR
    coalesce(nullif(payload->>'$.metadata.name',''),name)<>name) THEN 400
 WHEN method=2 AND (name IS NULL OR typeof(name)<>'text' OR length(name) NOT BETWEEN 1 AND 253
    OR name GLOB '*[^a-z0-9.-]*' OR name GLOB '[-.]*' OR name GLOB '*[-.]') THEN 422
 WHEN resource='pods' AND method IN (2,8,256) AND sub IS NULL
    AND json_type(payload,'$.spec.activeDeadlineSeconds') IS NOT NULL AND (
      json_type(payload,'$.spec.activeDeadlineSeconds')<>'integer' OR payload->>'$.spec.activeDeadlineSeconds'<=0
      OR payload->>'$.spec.activeDeadlineSeconds'>doc->>'$.spec.activeDeadlineSeconds') THEN 422
 WHEN method=2 AND doc IS NOT NULL THEN 409
 WHEN method=2 THEN 201
 WHEN item IS NOT NULL AND doc IS NULL THEN 404
 WHEN method IN(8,256) AND payload->>'$.metadata.resourceVersion'<>doc->>'$.metadata.resourceVersion' THEN 409
 ELSE 200 END,query
FROM target LEFT JOIN objects USING(resource,ns,name);

-- write-only
UPDATE operation SET payload=json_set(payload,'$.spec',json(changes.spec)) FROM apply_changes changes
 WHERE method=256 AND code<300 AND instr(resource,'.');
-- Merge a strategic patch by container name, retaining the rest of the
-- existing single-container workload template on image-only updates.
UPDATE operation SET payload=json_set(payload,'$.spec.template.spec.containers[0]',
 json_patch(prior->'$.spec.template.spec.containers[0]',payload->'$.spec.template.spec.containers[0]'))
 WHERE resource IN ('daemonsets','deployments','replicasets','replicationcontrollers','statefulsets')
 AND method=256 AND code<300 AND (SELECT media FROM route)='application/strategic-merge-patch+json'
 AND json_array_length(payload,'$.spec.template.spec.containers')=1
 AND payload->>'$.spec.template.spec.containers[0].name'=prior->>'$.spec.template.spec.containers[0].name';
-- end-write
DELETE FROM hook_calls;
-- write-only
INSERT INTO review(error,message) SELECT 422,'matchConditions compilation failed: expected a supported string comparison'
 FROM operation WHERE version='admissionregistration.k8s.io/v1' AND method IN(2,8,256) AND code<300
 AND EXISTS(SELECT source FROM conditions EXCEPT SELECT source FROM predicates);
INSERT INTO review
 SELECT uuid_v4(),CASE method WHEN 2 THEN 'CREATE' WHEN 16 THEN 'DELETE' ELSE 'UPDATE' END,
 iif(instr(resource,'.'),substr(resource,1,instr(resource,'.')-1),resource),ns,name,
 iif(version='v1','',substr(version,1,instr(version,'/')-1)),substr(version,instr(version,'/')+1),kind,
 CASE WHEN method=16 THEN NULL WHEN method=256 THEN json_patch(prior,payload)
   ELSE json_set(payload,'$.kind',kind,'$.apiVersion',version,'$.metadata.namespace',nullif(ns,''),'$.metadata.name',name) END,
 prior,NULL,NULL
 FROM operation WHERE code<300 AND method<>1 AND name IS NOT NULL AND (SELECT sub FROM route) IS NULL
 AND version<>'admissionregistration.k8s.io/v1'
 AND EXISTS(SELECT 1 FROM objects WHERE resource IN ('validatingwebhookconfigurations','mutatingwebhookconfigurations'));
-- end-write
-- Admission sees CONNECT requests before any protocol upgrade. WebSocket
-- clients use GET and SPDY clients use POST for the same subresource.
INSERT INTO review
 SELECT uuid_v4(),'CONNECT',r.resource,r.ns,r.item,'','v1',
  iif(sub='attach','PodAttachOptions','PodExecOptions'),
  json_object('kind',iif(sub='attach','PodAttachOptions','PodExecOptions'),'apiVersion','v1',
    'container',(SELECT substr(value,11) FROM json_each('['||replace(json_quote(r.query),'&','","')||']')
      WHERE value LIKE 'container=%' LIMIT 1),
    'stdin',json(iif(instr('&'||r.query||'&','&stdin=true&'),'true','false')),
    'stdout',json(iif(instr('&'||r.query||'&','&stdout=true&'),'true','false')),
    'stderr',json(iif(instr('&'||r.query||'&','&stderr=true&'),'true','false')),
    'tty',json(iif(instr('&'||r.query||'&','&tty=true&'),'true','false'))),
   NULL,NULL,NULL
 FROM route r WHERE r.sub IN ('attach','exec') AND r.resource='pods' AND r.ver='v1'
  AND (SELECT code FROM operation)=200
  AND EXISTS(SELECT 1 FROM objects WHERE resource IN ('validatingwebhookconfigurations','mutatingwebhookconfigurations'));
UPDATE review SET error=400,message='Webhook does not support dry-run'
 WHERE instr('&'||(SELECT query FROM route)||'&','&dryRun=All&') AND EXISTS(
 SELECT 1 FROM matching_hooks WHERE coalesce(hook->>'$.sideEffects','Unknown') NOT IN ('None','NoneOnDryRun'));
INSERT INTO hook_calls SELECT * FROM matching_hooks WHERE EXISTS(SELECT 1 FROM review WHERE error IS NULL);
UPDATE operation SET code=501 WHERE code=200 AND (SELECT sub FROM route)='attach';
UPDATE operation SET code=(SELECT error FROM review) WHERE (SELECT error FROM review) IS NOT NULL;
-- write-only
UPDATE operation SET payload=(SELECT candidate FROM review),method=iif(method=256,8,method)
 WHERE code<300 AND method<>16 AND (SELECT sub FROM route) IS NULL AND EXISTS(SELECT 1 FROM hook_calls);
UPDATE operation SET code=422 WHERE code<300 AND method IN(2,8)
 AND EXISTS(SELECT 1 FROM hook_calls) AND (payload->>'$.metadata.name' IS NOT name
 OR coalesce(payload->>'$.metadata.namespace','')<>ns OR payload->>'$.kind' IS NOT kind
 OR payload->>'$.apiVersion' IS NOT version);
DELETE FROM patch_input;
DELETE FROM hook_result;

-- A normal PUT or PATCH must not overwrite independently managed status.
UPDATE operation SET payload=CASE WHEN json_type(prior,'$.status') IS NULL THEN json_remove(payload,'$.status')
 ELSE json_set(payload,'$.status',json(prior->'$.status')) END
 WHERE resource IN ('flowschemas','prioritylevelconfigurations','daemonsets','deployments','replicasets','replicationcontrollers')
 AND code<300 AND method IN (2,8,256) AND (SELECT sub FROM route) IS NULL
 AND (method<>256 OR json_type(payload,'$.status') IS NOT NULL);

-- For CRDs with a status subresource, only /status can change controller state.
UPDATE operation SET payload=CASE WHEN json_type(prior,'$.status') IS NULL THEN json_remove(payload,'$.status')
 ELSE json_set(payload,'$.status',json(prior->'$.status')) END
 FROM custom_versions c WHERE c.resource=operation.resource AND c.version=operation.version
 AND c.has_status AND code<300 AND method IN (2,8,256) AND (SELECT sub FROM route) IS NULL
 AND (method<>256 OR json_type(payload,'$.status') IS NOT NULL);

-- Writes persist defaults in effect at admission. Reads overlay the current
-- schema without changing the stored object or its resourceVersion.
UPDATE operation SET payload=json_patch(c.defaults,iif(method=256,json_patch(prior,payload),payload)),
 method=iif(method=256,8,method)
 FROM custom_versions c WHERE c.resource=operation.resource AND c.version=operation.version
 AND code<300 AND method IN(2,8,256) AND c.defaults<>'{}';

-- Apply container defaults after mutation, including newly injected init containers.
UPDATE operation SET payload=json_set(payload,'$.spec.initContainers',json((
 SELECT json_group_array(json_insert(value,'$.terminationMessagePolicy','File','$.terminationMessagePath','/dev/termination-log'))
 FROM json_each(payload,'$.spec.initContainers'))))
 WHERE code=201 AND resource='pods' AND json_type(payload,'$.spec.initContainers')='array';

-- Validate the effective Pod, including changes made by mutation hooks.
UPDATE operation SET code=422 WHERE code=201 AND resource='pods' AND (
    coalesce(json_array_length(payload,'$.spec.containers'),0) NOT BETWEEN 1 AND iif(EXISTS(SELECT 1 FROM images),32,1)
    OR EXISTS(SELECT 1 FROM json_each(payload,'$.spec.containers')
       WHERE type<>'object' OR json_type(value,'$.image') IS NOT 'text' OR json_type(value,'$.name') IS NOT 'text')
    OR coalesce(json_array_length(payload,'$.spec.initContainers'),0)>iif(EXISTS(SELECT 1 FROM images),32,0)
    OR EXISTS(SELECT 1 FROM json_each(payload,'$.spec.initContainers')
       WHERE type<>'object' OR json_type(value,'$.image') IS NOT 'text' OR json_type(value,'$.name') IS NOT 'text')
    OR EXISTS(SELECT 1 FROM (SELECT value FROM json_each(payload,'$.spec.containers')
       UNION ALL SELECT value FROM json_each(payload,'$.spec.initContainers'))
       GROUP BY value->>'$.name' HAVING count(*)>1)
    OR (NOT EXISTS(SELECT 1 FROM images) AND (json_type(payload,'$.spec.containers[0].command') IS NOT NULL
    OR json_type(payload,'$.spec.containers[0].args') IS NOT NULL)));

-- Compare JSON fields by path and typed value so that client-side map
-- ordering cannot turn a metadata update into a change of Pod spec.
WITH updates AS (
 SELECT resource,prior,iif(method=256,json_patch(prior,payload),payload) AS candidate
 FROM operation WHERE code=200 AND method IN (8,256) AND (SELECT sub FROM route) IS NOT 'status' AND
 (resource='pods' OR (resource IN ('secrets','configmaps') AND prior->>'$.immutable'=1))
), fields AS (
 SELECT iif(resource='pods',json_remove(prior,'$.spec.activeDeadlineSeconds'),prior) AS prev,
   iif(resource='pods',json_remove(candidate,'$.spec.activeDeadlineSeconds'),candidate) AS next,value AS path FROM updates,
 json_each(iif(resource='pods','["$.spec"]','["$.immutable","$.data","$.binaryData"]'))
)
UPDATE operation SET code=422 WHERE EXISTS(
 SELECT 1 FROM fields WHERE
 EXISTS(SELECT fullkey,type,atom FROM json_tree(prev,fields.path)
        EXCEPT SELECT fullkey,type,atom FROM json_tree(next,fields.path))
 OR EXISTS(SELECT fullkey,type,atom FROM json_tree(next,fields.path)
        EXCEPT SELECT fullkey,type,atom FROM json_tree(prev,fields.path)));

-- A connected cluster reserves the Service address for its entire lifetime.
-- ExternalName records own no virtual IP. A type change drops the
-- previous allocation before any endpoint or DNS refresh.
UPDATE operation SET code=422 WHERE resource='services' AND method IN(2,8,256)
 AND code<300 AND EXISTS(SELECT 1 FROM
 (SELECT iif(method=256,json_patch(prior,payload),payload) AS spec)
 WHERE spec->>'$.spec.type'='ExternalName' AND
  (json_type(spec,'$.spec.externalName') IS NOT 'text'
   OR length(spec->>'$.spec.externalName') NOT BETWEEN 1 AND 253
   OR spec->>'$.spec.externalName' GLOB '*[^a-z0-9.-]*'
   OR spec->>'$.spec.externalName' GLOB '*..*'
   OR EXISTS(SELECT 1 FROM json_each('['||replace(json_quote(spec->>'$.spec.externalName'),'.','","')||']')
     WHERE length(value) NOT BETWEEN 1 AND 63 OR value GLOB '-*' OR value GLOB '*-')
   OR (method=2 AND coalesce(spec->>'$.spec.clusterIP','')<>'')));
-- IntOrString is serialized as zero by clients when targetPort is omitted.
UPDATE operation SET payload=json_set(payload,'$.spec.ports',json((
 SELECT json_group_array(json_insert(CASE WHEN type='object' AND coalesce(value->>'$.targetPort',0)=0
  THEN json_set(value,'$.targetPort',value->>'$.port') ELSE value END,'$.protocol','TCP') ORDER BY key)
 FROM json_each(payload,'$.spec.ports'))))
 WHERE resource='services' AND method IN(2,8,256) AND code<300
 AND json_type(payload,'$.spec.ports')='array'
 AND NOT EXISTS(SELECT 1 FROM json_each(payload,'$.spec.ports') WHERE type<>'object');
-- A policy-only downgrade drops the server-assigned secondary family.
UPDATE operation SET payload=json_insert(payload,
 '$.spec.ipFamilies',json_array(prior->>'$.spec.ipFamilies[0]'),
 '$.spec.clusterIPs',json_array(prior->>'$.spec.clusterIP'))
 WHERE resource='services' AND method=256 AND code<300
 AND payload->>'$.spec.ipFamilyPolicy'='SingleStack' AND json_array_length(prior,'$.spec.ipFamilies')=2;
UPDATE operation SET code=422 WHERE EXISTS(
 SELECT 1 FROM service_candidate c WHERE address IS NULL OR (address<>'None' AND address NOT IN (SELECT ip FROM service_ips))
 OR (previous IS NOT NULL AND previous<>address)
 OR (address<>'None' AND previous IS NULL AND EXISTS(
   SELECT 1 FROM objects o JOIN service_ips used ON used.ip=o.doc->>'$.spec.clusterIP'
   WHERE o.resource='services' AND used.slot=(SELECT slot FROM service_ips WHERE ip=address)))
 OR coalesce(doc->>'$.spec.ipFamilyPolicy','SingleStack') NOT IN ('SingleStack','PreferDualStack','RequireDualStack')
 OR (json_type(doc,'$.spec.ipFamilies') IS NOT NULL AND (
   json_type(doc,'$.spec.ipFamilies')<>'array' OR json_array_length(doc,'$.spec.ipFamilies') NOT BETWEEN 1 AND 2
   OR EXISTS(SELECT 1 FROM json_each(doc,'$.spec.ipFamilies') WHERE value IS NULL OR value NOT IN ('IPv4','IPv6'))
   OR doc->>'$.spec.ipFamilies[0]'=doc->>'$.spec.ipFamilies[1]'
   OR (address<>'None' AND doc->>'$.spec.ipFamilies[0]'<>(SELECT family FROM service_ips WHERE ip=address))
   OR (json_array_length(doc,'$.spec.ipFamilies')=2 AND coalesce(doc->>'$.spec.ipFamilyPolicy','SingleStack')='SingleStack')))
 OR (doc->>'$.spec.clusterIPs[0]' IS NOT NULL AND doc->>'$.spec.clusterIPs[0]'<>address)
 OR (json_type(doc,'$.spec.clusterIPs') IS NOT NULL AND (
   json_type(doc,'$.spec.clusterIPs')<>'array' OR json_array_length(doc,'$.spec.clusterIPs')>2
   OR EXISTS(SELECT 1 FROM json_each(doc,'$.spec.clusterIPs') WHERE type<>'text')))
 OR (doc->>'$.spec.clusterIPs[1]' IS NOT NULL AND NOT EXISTS(
   SELECT 1 FROM service_ips a JOIN service_ips b USING(slot) WHERE a.ip=address AND b.ip=doc->>'$.spec.clusterIPs[1]'
    AND a.family<>b.family AND doc->>'$.spec.ipFamilyPolicy' IN ('RequireDualStack','PreferDualStack')))
 OR coalesce(doc->>'$.spec.type','ClusterIP') NOT IN ('ClusterIP','LoadBalancer')
 OR (address='None' AND doc->>'$.spec.type'='LoadBalancer')
 OR (address<>'None' AND coalesce(json_array_length(doc,'$.spec.ports'),0)=0)
 OR (json_type(doc,'$.spec.ports') IS NOT NULL AND json_type(doc,'$.spec.ports')<>'array')
 OR json_array_length(doc,'$.spec.ports')>8
 OR EXISTS(SELECT 1 FROM json_each(doc,'$.spec.ports') WHERE type<>'object'
  OR coalesce(value->>'$.protocol','TCP') NOT IN ('TCP','UDP')
  OR json_type(value,'$.port') IS NOT 'integer' OR value->>'$.port' NOT BETWEEN 1 AND 65535
  OR (json_array_length(doc,'$.spec.ports')>1 AND coalesce(value->>'$.name','')='')
  OR (json_type(value,'$.targetPort') IS NOT NULL AND NOT (
    (json_type(value,'$.targetPort')='integer' AND value->>'$.targetPort' BETWEEN 1 AND 65535)
    OR (json_type(value,'$.targetPort')='text' AND length(value->>'$.targetPort') BETWEEN 1 AND 15
       AND value->>'$.targetPort' NOT GLOB '*[^a-z0-9-]*'))))
 OR EXISTS(SELECT 1 FROM json_each(doc,'$.spec.ports') WHERE type='object' GROUP BY value->>'$.name' HAVING count(*)>1)
 OR EXISTS(SELECT 1 FROM json_each(doc,'$.spec.ports') WHERE type='object' GROUP BY value->>'$.port',coalesce(value->>'$.protocol','TCP') HAVING count(*)>1));
UPDATE operation SET payload=json_set(payload,'$.spec.clusterIP',(SELECT address FROM service_candidate))
 WHERE resource='services' AND code<300 AND method IN (2,8,256) AND EXISTS(SELECT 1 FROM service_candidate);

-- Validate the effective template after merge, before any child is started.
WITH candidates AS (
 SELECT resource,CASE WHEN (SELECT sub FROM route)='scale' THEN json_set(prior,'$.spec.replicas',payload->>'$.spec.replicas')
        WHEN method=256 THEN json_patch(prior,payload)
        ELSE payload END AS candidate
 FROM operation WHERE code<300 AND method IN (2,8,256)
 AND (SELECT sub FROM route) IS NOT 'status'
 AND resource IN ('deployments','replicasets','jobs','replicationcontrollers','daemonsets','statefulsets')
)
UPDATE operation SET code=422 WHERE EXISTS(
 SELECT 1 FROM candidates WHERE
   (json_type(candidate,'$.spec.replicas') IS NOT NULL AND
      (json_type(candidate,'$.spec.replicas')<>'integer' OR candidate->>'$.spec.replicas' NOT BETWEEN 0 AND 64))
   OR (json_type(candidate,'$.spec.template.metadata') IS NOT NULL
      AND json_type(candidate,'$.spec.template.metadata')<>'object')
   OR json_array_length(candidate,'$.spec.template.spec.containers') IS NOT 1
   OR json_type(candidate,'$.spec.template.spec.containers[0].name') IS NOT 'text'
   OR json_type(candidate,'$.spec.template.spec.containers[0].image') IS NOT 'text'
   OR (NOT EXISTS(SELECT 1 FROM images) AND (json_type(candidate,'$.spec.template.spec.containers[0].command') IS NOT NULL
   OR json_type(candidate,'$.spec.template.spec.containers[0].args') IS NOT NULL))
   OR (resource='jobs' AND (coalesce(candidate->>'$.spec.completions',1) NOT BETWEEN 1 AND 64
     OR coalesce(candidate->>'$.spec.parallelism',1) NOT BETWEEN 0 AND 64
     OR coalesce(json_type(candidate,'$.spec.completions'),'integer')<>'integer'
     OR coalesce(json_type(candidate,'$.spec.parallelism'),'integer')<>'integer'
     OR (json_type(candidate,'$.spec.backoffLimitPerIndex') IS NOT NULL AND
       (candidate->>'$.spec.completionMode' IS NOT 'Indexed' OR json_type(candidate,'$.spec.backoffLimitPerIndex')<>'integer'
         OR candidate->>'$.spec.backoffLimitPerIndex'<0))
     OR (json_type(candidate,'$.spec.maxFailedIndexes') IS NOT NULL AND
       (json_type(candidate,'$.spec.backoffLimitPerIndex') IS NULL OR json_type(candidate,'$.spec.maxFailedIndexes')<>'integer'
         OR candidate->>'$.spec.maxFailedIndexes' NOT BETWEEN 0 AND candidate->>'$.spec.completions'))
     OR (json_type(candidate,'$.spec.successPolicy') IS NOT NULL AND
       (candidate->>'$.spec.completionMode' IS NOT 'Indexed' OR coalesce(json_array_length(candidate,'$.spec.successPolicy.rules'),0) NOT BETWEEN 1 AND 20
       OR EXISTS(SELECT 1 FROM json_each(candidate,'$.spec.successPolicy.rules') r
         WHERE coalesce(r.value->>'$.succeededIndexes',r.value->>'$.succeededCount') IS NULL
          OR r.value->>'$.succeededIndexes' GLOB '*[^0-9,-]*' OR r.value->>'$.succeededIndexes'=''
          OR r.value->>'$.succeededCount' NOT BETWEEN 1 AND candidate->>'$.spec.completions')))
     OR coalesce(candidate->>'$.spec.template.spec.restartPolicy','') NOT IN ('Never','OnFailure'))));
UPDATE operation SET code=400 WHERE code=200 AND method=16 AND name IS NULL AND resource NOT IN ('serviceaccounts','poddisruptionbudgets') AND (SELECT key FROM options) IS NULL
 AND NOT (resource='certificatesigningrequests' AND (SELECT nullif(signer,'') FROM options) IS NOT NULL);

 INSERT INTO review(error,message) SELECT code,message FROM schema_errors;
UPDATE operation SET code=(SELECT error FROM review WHERE error IS NOT NULL LIMIT 1)
 WHERE code<300 AND EXISTS(SELECT 1 FROM review WHERE error IS NOT NULL);
UPDATE operation SET payload=pruned_object.doc,method=iif(method=256,8,method) FROM pruned_object
 WHERE instr(resource,'.') AND code<300 AND method IN(2,8,256);
UPDATE operation SET code=422 WHERE code<300 AND resource='customresourcedefinitions'
 AND method IN(2,8,256) AND (SELECT sub FROM route) IS NULL AND EXISTS(SELECT 1 FROM invalid_definition);
-- Validate the effective object after merge, JSON Patch and mutation.
UPDATE operation SET code=policy_admit(resource,ns,
    CASE WHEN method=256 THEN json_patch(prior,payload) ELSE payload END,
    prior,(SELECT principal FROM access_result),code)
 WHERE method IN (2,8,256) AND code<300 AND (SELECT sub FROM route) IS NULL
 AND resource IN ('networkpolicies','ciliumnetworkpolicies','ciliumclusterwidenetworkpolicies',
  'pods','replicationcontrollers','replicasets','deployments','statefulsets','daemonsets','jobs','podtemplates','namespaces');
UPDATE operation SET code=422 WHERE resource='customresourcedefinitions'
 AND method IN (2,8,256) AND code<300 AND
 (name IN ('ciliumnetworkpolicies.cilium.io','ciliumclusterwidenetworkpolicies.cilium.io') OR payload->>'$.spec.group'='cilium.io');
-- end-write
INSERT INTO output SELECT code,json_object('kind','Status','apiVersion','v1','code',code,
 'status','Failure','message',coalesce((SELECT message FROM review WHERE message IS NOT NULL LIMIT 1),coalesce(resource,(SELECT path FROM route))||' '||ifnull(name,'')||' (HTTP '||code||')'),
 'reason',CASE code WHEN 403 THEN 'Forbidden' WHEN 500 THEN 'InternalError' WHEN 404 THEN 'NotFound' WHEN 409 THEN iif(method=2,'AlreadyExists','Conflict')
 WHEN 422 THEN 'Invalid' WHEN 405 THEN 'MethodNotAllowed' ELSE 'BadRequest' END)
 FROM operation WHERE code>=400;

-- write-only
UPDATE revision SET rv=rv+1 WHERE EXISTS(SELECT 1 FROM operation WHERE code<300 AND method<>1
 AND NOT instr('&'||query||'&','&dryRun=All&'));
-- Record an admitted eviction before controllers account for the lost
-- Pod. Rejected requests and ordinary deletes do not carry this condition.
UPDATE objects SET doc=json_set(doc,'$.metadata.resourceVersion',cast((SELECT rv FROM revision) AS TEXT),
 '$.status.conditions',json_insert(coalesce(doc->'$.status.conditions','[]'),'$[#]',
   json_object('type','DisruptionTarget','status','True','reason','EvictionByEvictionAPI',
     'lastTransitionTime',strftime('%FT%TZ','now'))))
 WHERE resource='pods' AND (SELECT path FROM route) LIKE '%/eviction'
 AND (resource,ns,name) IN (SELECT resource,ns,name FROM operation WHERE code=200 AND method=16);
UPDATE objects SET doc=json_set(doc,'$.metadata.deletionTimestamp',strftime('%FT%TZ','now'),
 '$.metadata.resourceVersion',cast((SELECT rv FROM revision) AS TEXT))
 WHERE resource='pods' AND json_array_length(doc,'$.metadata.finalizers')>0 AND (resource,ns,name) IN
 (SELECT resource,ns,name FROM operation WHERE code=200 AND method=16);
DELETE FROM objects WHERE (resource,ns,name) IN
 (SELECT resource,ns,name FROM operation WHERE code=200 AND method=16)
 AND (resource<>'pods' OR coalesce(json_array_length(doc,'$.metadata.finalizers'),0)=0);
DELETE FROM objects WHERE (resource,ns,name) IN
 (SELECT resource,ns,name FROM selected WHERE (SELECT method=16 AND code=200 AND name IS NULL FROM operation));
INSERT INTO output SELECT 200,coalesce(prior,'{"apiVersion":"v1","kind":"Status","status":"Success"}')
 FROM operation WHERE method=16 AND code=200;

INSERT INTO candidate_objects
SELECT resource,ns,name,json_set(
 CASE WHEN method=2 AND resource IN ('persistentvolumes','persistentvolumeclaims','volumeattachments') THEN
        json_set(payload,'$.status',json(CASE resource WHEN 'persistentvolumes' THEN '{"phase":"Available"}'
          WHEN 'persistentvolumeclaims' THEN '{"phase":"Pending"}' ELSE '{"attached":false}' END))
      WHEN (SELECT sub FROM route)='scale' THEN json_set(prior,'$.spec.replicas',payload->>'$.spec.replicas')
      WHEN (SELECT sub FROM route)='status' AND (instr(resource,'.') OR resource IN status_only) THEN
        json_set(prior,'$.status',json(iif(method=256,json_patch(prior,payload),payload)->'$.status'))
      WHEN resource='nodes' AND method IN (8,256) THEN
        json_set(prior,'$.metadata',json(iif(method=256,json_patch(prior,payload),payload)->'$.metadata'))
      WHEN resource='pods' AND method IN (8,256) THEN
        json_set(iif(payload->>'$.spec.activeDeadlineSeconds' IS NULL,prior,
          json_set(prior,'$.spec.activeDeadlineSeconds',payload->>'$.spec.activeDeadlineSeconds')),
          '$.metadata',json(iif(method=256,json_patch(prior,payload),payload)->'$.metadata'))
      WHEN (SELECT sub FROM route)='finalize' THEN json_set(prior,'$.spec',json(payload->'$.spec'))
      WHEN method=256 THEN json_patch(prior,payload) ELSE payload END,
 '$.apiVersion',coalesce((SELECT storage_version FROM custom_versions c WHERE c.resource=operation.resource
    AND c.version=operation.version),version),'$.kind',kind,'$.metadata.name',name,
 '$.metadata.namespace',nullif(ns,''),'$.metadata.resourceVersion',cast(rv AS TEXT),
 '$.metadata.uid',coalesce(prior->>'$.metadata.uid',uuid_v4()),
 '$.metadata.creationTimestamp',coalesce(prior->>'$.metadata.creationTimestamp',strftime('%FT%TZ','now')))
 FROM operation,revision WHERE code<300 AND method IN(2,8,256);
UPDATE candidate_objects SET doc=json_set(doc,
 '$.spec.selector.matchLabels."batch.kubernetes.io/controller-uid"',doc->>'$.metadata.uid',
 '$.spec.template.metadata.labels."batch.kubernetes.io/controller-uid"',doc->>'$.metadata.uid',
 '$.spec.template.metadata.labels."controller-uid"',doc->>'$.metadata.uid',
 '$.spec.template.metadata.labels."batch.kubernetes.io/job-name"',name,
 '$.spec.template.metadata.labels."job-name"',name)
 WHERE resource='jobs' AND (ns,name) IN (SELECT ns,name FROM operation WHERE resource='jobs' AND code=201)
 AND NOT coalesce(doc->>'$.spec.manualSelector',0);
UPDATE candidate_objects SET doc=json_set(doc,'$.status',json_object(
 'acceptedNames',json(doc->'$.spec.names'),
 'storedVersions',json((SELECT json_group_array(value->>'$.name') FROM json_each(doc,'$.spec.versions') WHERE value->>'$.storage')),
 'conditions',json_array(json_object('type','NamesAccepted','status','True','reason','NoConflicts'),
                         json_object('type','Established','status','True','reason','InitialNamesAccepted'))))
 WHERE resource='customresourcedefinitions' AND name IN
 (SELECT name FROM operation WHERE resource='customresourcedefinitions' AND method IN(2,8,256)
  AND code<300 AND (SELECT sub FROM route) IS NULL);
UPDATE candidate_objects SET doc=json_set(candidate_objects.doc,
 '$.metadata.generation',coalesce(prior->>'$.metadata.generation',0)+(prior->'$.spec' IS NOT candidate_objects.doc->'$.spec'))
 FROM operation a WHERE (instr(a.resource,'.') OR a.resource IN ('poddisruptionbudgets','daemonsets','flowschemas','prioritylevelconfigurations','statefulsets')) AND a.code<300 AND a.method IN (2,8,256)
 AND (SELECT sub FROM route) IS NULL
 AND candidate_objects.resource=a.resource AND candidate_objects.ns=a.ns AND candidate_objects.name=a.name;
UPDATE candidate_objects SET doc=json_set(candidate_objects.doc,
 '$.metadata.generation',coalesce(prior->>'$.metadata.generation',0)+(prior->'$.spec' IS NOT candidate_objects.doc->'$.spec'),
 '$.metadata.annotations."deployment.kubernetes.io/revision"',
 cast(coalesce(prior->>'$.metadata.annotations."deployment.kubernetes.io/revision"',0)+
      (prior->'$.spec.template' IS NOT candidate_objects.doc->'$.spec.template') AS TEXT))
 FROM operation a WHERE a.resource='deployments' AND a.code<300 AND a.method IN (2,8,256)
 AND candidate_objects.resource=a.resource AND candidate_objects.ns=a.ns AND candidate_objects.name=a.name;
UPDATE candidate_objects SET doc=json_set(doc,'$.spec',json((SELECT prior FROM operation)->'$.spec'))
 WHERE (SELECT sub FROM route)='status' AND NOT instr(resource,'.') AND resource NOT IN status_only AND (resource,ns,name) IN
 (SELECT resource,ns,name FROM operation WHERE code=200 AND method IN (8,256));
-- An omitted policyTypes isolates ingress, plus egress when rules are present.
UPDATE candidate_objects SET doc=json_set(doc,'$.spec.policyTypes',
 json(iif(json_array_length(doc,'$.spec.egress')>0,'["Ingress","Egress"]','["Ingress"]')))
 WHERE resource='networkpolicies' AND coalesce(json_array_length(doc,'$.spec.policyTypes'),0)=0;
UPDATE candidate_objects SET doc=CASE WHEN doc->>'$.spec.type'='ExternalName'
 THEN json_remove(doc,'$.spec.clusterIP','$.spec.clusterIPs','$.spec.ipFamilies','$.spec.ipFamilyPolicy')
 ELSE json_insert(json_remove(doc,'$.spec.externalName'),'$.spec.type','ClusterIP',
   '$.spec.sessionAffinity','None','$.spec.internalTrafficPolicy','Cluster') END
 WHERE resource='services' AND (SELECT sub FROM route) IS NULL;
UPDATE candidate_objects SET doc=json_set(doc,
 '$.spec.clusterIPs',json_array(doc->>'$.spec.clusterIP'),
 '$.spec.ipFamilies',json_array(coalesce(doc->>'$.spec.ipFamilies[0]',
    (SELECT family FROM service_ips WHERE ip=doc->>'$.spec.clusterIP'),'IPv4')),
 '$.spec.ipFamilyPolicy',coalesce(doc->>'$.spec.ipFamilyPolicy','SingleStack'))
 WHERE resource='services' AND (SELECT sub FROM route) IS NULL AND doc->>'$.spec.clusterIP' IS NOT NULL;
UPDATE candidate_objects SET doc=json_set(doc,
 '$.spec.ipFamilies[#]',iif(doc->>'$.spec.ipFamilies[0]'='IPv4','IPv6','IPv4'),
 '$.spec.clusterIPs',json(iif(doc->>'$.spec.clusterIP'='None','["None"]',
    json_array(doc->>'$.spec.clusterIP',(SELECT b.ip FROM service_ips a JOIN service_ips b USING(slot)
      WHERE a.ip=doc->>'$.spec.clusterIP' AND a.family<>b.family)))))
 WHERE resource='services' AND (SELECT sub FROM route) IS NULL
 AND doc->>'$.spec.ipFamilyPolicy' IN ('PreferDualStack','RequireDualStack');
-- A load balancer controller may publish ingress via the status subresource.
-- Keep it pending until then and preserve status on normal Service updates.
UPDATE candidate_objects SET doc=json_set(doc,'$.status',
  json(coalesce((SELECT prior FROM operation)->'$.status','{"loadBalancer":{}}')))
 WHERE resource='services' AND (SELECT sub FROM route) IS NULL;
-- Approval cannot write a certificate. A normal CSR update cannot
-- smuggle a decision into status or modify the original signing request.
UPDATE candidate_objects SET doc=json_set(doc,'$.status',json('{}'))
 WHERE resource='certificatesigningrequests' AND (SELECT method FROM operation)=2;
UPDATE candidate_objects SET doc=json_set(doc,'$.spec',json((SELECT prior FROM operation)->'$.spec'),
 '$.status',json(CASE (SELECT sub FROM route)
   WHEN 'approval' THEN json_set(coalesce((SELECT prior FROM operation)->'$.status','{}'),
      '$.conditions',json(coalesce(doc->'$.status.conditions','[]')))
   WHEN 'status' THEN coalesce(doc->'$.status','{}')
   ELSE coalesce((SELECT prior FROM operation)->'$.status','{}') END))
 WHERE resource='certificatesigningrequests' AND (SELECT method FROM operation) IN (8,256);
UPDATE candidate_objects SET doc=json_set(candidate_objects.doc,'$.spec.overhead',json(rc.doc->'$.overhead.podFixed'))
 FROM objects rc WHERE candidate_objects.resource='pods' AND rc.resource='runtimeclasses'
 AND rc.name=candidate_objects.doc->>'$.spec.runtimeClassName' AND json_type(rc.doc,'$.overhead.podFixed')='object'
 AND (SELECT method FROM operation)=2;
UPDATE candidate_objects SET doc=json_set(doc,'$.status.phase','Active','$.metadata.labels."kubernetes.io/metadata.name"',name)
 WHERE resource='namespaces' AND name IN
 (SELECT name FROM operation WHERE resource='namespaces' AND method=2 AND code=201);

-- Return the admitted representation before any persistence, ownership
-- changes, container launch, watch event or controller scheduling.
INSERT INTO output SELECT code,doc FROM candidate_objects JOIN operation USING(resource,ns,name)
 WHERE instr('&'||query||'&','&dryRun=All&');
DELETE FROM candidate_objects WHERE EXISTS(SELECT 1 FROM operation WHERE instr('&'||query||'&','&dryRun=All&'));
DELETE FROM operation WHERE instr('&'||query||'&','&dryRun=All&');

UPDATE candidate_objects SET doc=json_set(doc,'$.metadata.ownerReferences',
 json(CASE WHEN m.matches THEN m.refs ELSE
   (SELECT json_group_array(json(value)) FROM json_each(doc,'$.metadata.ownerReferences')
    WHERE value->>'$.uid' IS NOT m.uid) END))
 FROM job_members m WHERE resource='pods' AND doc->>'$.metadata.uid'=m.child AND
 (NOT m.matches OR NOT EXISTS(SELECT 1 FROM json_each(doc,'$.metadata.ownerReferences') WHERE value->>'$.controller'));
DELETE FROM owned WHERE child IN (SELECT child FROM job_members WHERE NOT matches);
INSERT OR REPLACE INTO applied_specs SELECT doc->>'$.metadata.uid',manager,spec
 FROM candidate_objects CROSS JOIN apply_request WHERE instr(resource,'.');
INSERT INTO objects SELECT * FROM candidate_objects WHERE true
 ON CONFLICT(resource,ns,name) DO UPDATE SET doc=excluded.doc;
DELETE FROM candidate_objects;
INSERT INTO objects
 SELECT 'controllerrevisions',ns,revision_name,history FROM daemon_snapshot WHERE true
 ON CONFLICT(resource,ns,name) DO UPDATE SET doc=json_set(objects.doc,
   '$.revision',excluded.doc->>'$.revision','$.metadata.resourceVersion',excluded.doc->>'$.metadata.resourceVersion')
 WHERE objects.doc->>'$.metadata.ownerReferences[0].uid'=excluded.doc->>'$.metadata.ownerReferences[0].uid'
 AND objects.doc->'$.data'=excluded.doc->'$.data';
INSERT INTO refresh_discovery SELECT 1 FROM operation WHERE resource='customresourcedefinitions'
 AND method<>1 AND code<300 AND (SELECT sub FROM route) IS NULL;
INSERT INTO refresh_budgets SELECT ns FROM operation WHERE resource='poddisruptionbudgets'
 AND code<300 AND method IN(2,8,256) AND (SELECT sub FROM route) IS NULL;
INSERT INTO refresh_volumes SELECT ns FROM operation
 WHERE code<300 AND resource IN ('secrets','configmaps','pods') AND method<>1
 AND EXISTS(SELECT 1 FROM volumes v WHERE v.ns=operation.ns AND v.source IS NOT NULL);

-- Reconciliation may immediately delete a terminal daemon Pod. Return
-- the accepted status even when its replacement has a different name.
INSERT INTO output SELECT code,doc FROM operation JOIN objects USING(resource,ns,name)
 WHERE code=200 AND method IN (8,256) AND resource='pods' AND (SELECT sub FROM route)='status'
 AND doc->>'$.status.phase' IN ('Failed','Succeeded');
INSERT INTO output SELECT code,doc FROM operation JOIN objects USING(resource,ns,name)
 WHERE code=200 AND method IN (8,256) AND resource='replicationcontrollers' AND (SELECT sub FROM route)='status';

-- Signal the native reconciliation loop for workload mutations only.
SELECT 1 FROM operation WHERE code<300 AND method<>1
 AND ((SELECT sub FROM route) IS NOT 'status' OR resource='replicationcontrollers' OR
      (resource='pods' AND EXISTS(SELECT 1 FROM actual a JOIN parents p ON p.uid=a.parent
       WHERE a.child=prior->>'$.metadata.uid' AND p.resource='daemonsets' AND a.doc->>'$.status.phase' IN ('Failed','Succeeded'))))
 AND (resource IN ('nodes','deployments','jobs','replicasets','replicationcontrollers','daemonsets')
   OR (resource='pods' AND method IN(8,16,256) AND
       (EXISTS(SELECT 1 FROM owned WHERE child=prior->>'$.metadata.uid')
        OR EXISTS(SELECT 1 FROM json_each(prior,'$.metadata.ownerReferences') WHERE value->>'$.kind'='Job'))));
-- end-write
-- Only a runtime-assigned address can be used as the HTTP destination.
INSERT INTO output SELECT -3,'10.42.0.'||t.slot||'/'||
 substr(r.path,length('/api/v1/namespaces/'||r.ns||'/pods/'||r.item||'/proxy/')+1)||
 iif(r.query<>'','?'||r.query,'')
 FROM operation a CROSS JOIN route r JOIN tasks t ON t.uid=a.prior->>'$.metadata.uid'
 WHERE a.code=200 AND a.method=1 AND r.sub='proxy' AND t.running
 AND t.exit_code IS NULL AND t.slot IS NOT NULL LIMIT 1;
INSERT INTO output SELECT -2,cid FROM operation CROSS JOIN requested_log
 WHERE code=200 AND method=1 AND (SELECT sub FROM route)='exec';
INSERT INTO output SELECT -1,read_log(fd) FROM operation CROSS JOIN requested_log
 WHERE code=200 AND method=1 AND (SELECT sub FROM route)='log';
INSERT INTO output SELECT code,CASE WHEN method=1 AND (SELECT metadata_only FROM route) THEN
 json_object('apiVersion','meta.k8s.io/v1','kind','PartialObjectMetadata','metadata',json(doc->'$.metadata'))
 WHEN (SELECT sub FROM route)='scale' THEN
 json_object('apiVersion','autoscaling/v1','kind','Scale','metadata',json(doc->'$.metadata'),
 'spec',json_object('replicas',coalesce(doc->>'$.spec.replicas',1)),
 'status',json_object('replicas',coalesce(doc->>'$.status.replicas',0)))
 WHEN resource='events' AND version<>doc->>'$.apiVersion' THEN
   (SELECT converted FROM event_documents e WHERE e.ns=operation.ns AND e.name=operation.name)
 WHEN resource='horizontalpodautoscalers' THEN json_set(doc,'$.apiVersion',version)
 WHEN instr(resource,'.') THEN json_set(iif(defaults='{}',doc,json_patch(defaults,doc)),'$.apiVersion',version)
 ELSE doc END FROM operation JOIN objects USING(resource,ns,name)
 LEFT JOIN (SELECT resource,version,defaults FROM custom_versions) USING(resource,version)
 WHERE code<300 AND method<>16 AND NOT EXISTS(SELECT 1 FROM output) AND coalesce((SELECT sub FROM route),'') NOT IN ('log','exec','proxy');
INSERT INTO output SELECT 200,json_object('kind',iif((SELECT metadata_only FROM route),'PartialObjectMetadataList',kind||'List'),
 'apiVersion',iif((SELECT metadata_only FROM route),'meta.k8s.io/v1',version),
 'metadata',json_object('resourceVersion',cast(rv AS TEXT)),
 'items',json((SELECT json_group_array(json(CASE WHEN (SELECT metadata_only FROM route) THEN
      json_object('apiVersion','meta.k8s.io/v1','kind','PartialObjectMetadata','metadata',json(doc->'$.metadata'))
    WHEN o.resource='events' AND a.version<>doc->>'$.apiVersion' THEN
      (SELECT converted FROM event_documents e WHERE e.ns=o.ns AND e.name=o.name)
    WHEN o.resource='horizontalpodautoscalers' THEN json_set(doc,'$.apiVersion',a.version) WHEN c.resource IS NULL THEN doc
    ELSE json_set(iif(c.defaults='{}',doc,json_patch(c.defaults,doc)),'$.apiVersion',a.version) END))
    FROM selected o LEFT JOIN custom_versions c ON c.resource=o.resource AND c.version=a.version)))
 FROM operation a,revision,options WHERE code=200 AND method=1 AND name IS NULL AND NOT stream;
-- write-only
DELETE FROM objects WHERE resource='pods' AND doc->>'$.metadata.deletionTimestamp' IS NOT NULL
 AND coalesce(json_array_length(doc,'$.metadata.finalizers'),0)=0 AND (resource,ns,name) IN
 (SELECT resource,ns,name FROM operation WHERE method IN(8,256) AND code=200);
INSERT INTO queued_pods SELECT * FROM queued_pods WHERE EXISTS(
 SELECT 1 FROM operation WHERE code IN(200,201) AND ((method=16 AND resource='pods') OR
 (method IN(2,8,256) AND resource='persistentvolumeclaims') OR (method IN(8,256) AND resource='nodes')));
-- end-write
-- Internal status zero hands the open connection to the LLVM stream dispatcher.
INSERT INTO output SELECT CASE WHEN resource NOT IN watchable THEN 405
 WHEN NOT send_initial AND since>0 AND since<(SELECT floor FROM history_floor) THEN 410
 WHEN NOT send_initial AND since>0 AND since<(SELECT min(rv) FROM changes) AND (SELECT min(seq) FROM changes)>1 THEN 410 ELSE 0 END,
 '{"kind":"Status","apiVersion":"v1","status":"Failure"}'
 FROM operation,options WHERE code=200 AND method=1 AND name IS NULL AND stream;
COMMIT;
