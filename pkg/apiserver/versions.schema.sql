-- The store uses one key per group and plural, shared by all served versions.
CREATE TEMP VIEW invalid_definition AS
 WITH definition AS (
  SELECT name,prior,iif(method=256,json_patch(prior,payload),payload) AS d
  FROM operation WHERE resource='customresourcedefinitions'
 )
 SELECT name FROM definition
 WHERE name IS NOT (d->>'$.spec.names.plural')||'.'||(d->>'$.spec.group')
 OR d->>'$.spec.names.plural' GLOB '*[^a-z0-9-]*' OR d->>'$.spec.names.plural'=''
 OR instr(d->>'$.spec.group','.')=0 OR d->>'$.spec.group' IN
    (SELECT substr(version,1,instr(version,'/')-1) FROM types WHERE instr(resource,'.')=0)
 OR coalesce(d->>'$.spec.scope','') NOT IN ('Cluster','Namespaced')
 OR json_type(d,'$.spec.names.kind') IS NOT 'text' OR d->>'$.spec.names.kind'=''
 OR (prior IS NOT NULL AND (prior->>'$.spec.scope' IS NOT d->>'$.spec.scope'
    OR prior->>'$.spec.names.kind' IS NOT d->>'$.spec.names.kind'))
 OR json_type(d,'$.spec.versions') IS NOT 'array'
 OR (SELECT count(*) FROM json_each(d,'$.spec.versions') WHERE value->>'$.storage')<>1
 OR EXISTS(SELECT 1 FROM json_each(d,'$.spec.versions')
     WHERE json_type(value,'$.name') IS NOT 'text' OR value->>'$.name' GLOB '*[^a-z0-9-]*' OR value->>'$.name'='')
 OR EXISTS(SELECT 1 FROM json_each(d,'$.spec.versions') GROUP BY value->>'$.name' HAVING count(*)>1);

-- Status-only updates retain the stored spec and metadata.
CREATE TEMP VIEW status_only AS
 SELECT resource FROM types WHERE resource IN (
 'daemonsets','deployments','replicasets','replicationcontrollers','statefulsets',
 'flowschemas','prioritylevelconfigurations','pods','nodes','poddisruptionbudgets',
 'customresourcedefinitions','persistentvolumes','persistentvolumeclaims','volumeattachments');
CREATE TEMP VIEW status_resources AS
 SELECT resource FROM status_only UNION ALL
 SELECT resource FROM types WHERE resource IN ('services','namespaces','jobs','certificatesigningrequests','ingresses');

CREATE TEMP VIEW served AS
 SELECT o.name AS resource,o.doc->>'$.spec.names.plural' AS plural,
  o.doc->>'$.spec.names.kind' AS kind,o.doc->>'$.spec.scope'='Namespaced' AS scoped,
  (o.doc->>'$.spec.group')||'/'||(v.value->>'$.name') AS version,
  (o.doc->>'$.spec.group')||'/'||(SELECT s.value->>'$.name' FROM json_each(o.doc,'$.spec.versions') s
    WHERE s.value->>'$.storage') AS storage_version,
  v.value->'$.schema.openAPIV3Schema' AS spec,
  (SELECT json_group_object(prop.key,json(prop.value->'$.default'))
   FROM json_each(v.value,'$.schema.openAPIV3Schema.properties') prop
   WHERE json_type(prop.value,'$.default') IS NOT NULL) AS defaults,
  json_type(v.value,'$.subresources.status') IS 'object' AS has_status
 FROM objects o,json_each(o.doc,'$.spec.versions') v
 WHERE o.resource='customresourcedefinitions' AND v.value->>'$.served';
CREATE TEMP TABLE custom_versions(resource,plural,kind,scoped,version,storage_version,spec,defaults,has_status,PRIMARY KEY(plural,version));
CREATE TEMP TRIGGER drop_custom AFTER DELETE ON objects WHEN old.resource='customresourcedefinitions' BEGIN
 DELETE FROM objects WHERE resource=old.name;
END;

CREATE TEMP VIEW groups AS
 WITH versions AS (
  SELECT DISTINCT substr(version,1,instr(version,'/')-1) AS name,version,
   json_object('groupVersion',version,'version',substr(version,instr(version,'/')+1)) AS entry
  FROM types WHERE version<>'v1'
 )
 SELECT name,json_object('name',name,'versions',json_group_array(json(entry) ORDER BY version DESC),
   'preferredVersion',json(entry)) AS doc,max(version) AS preferred FROM versions GROUP BY name;

-- Build the v2 representation from the same APIResourceLists that
-- individual discovery requests return. Cache only negotiated responses.
CREATE TEMP TABLE discovery_cache(path PRIMARY KEY,response);
CREATE TEMP VIEW aggregated_documents AS
 WITH entries AS MATERIALIZED (
  SELECT response->>'$.groupVersion' AS gv,r.value AS doc,r.value->>'$.name' AS name
  FROM endpoints e,json_each(e.response,'$.resources') r
  WHERE e.path='/api/v1' OR (e.path LIKE '/apis/%/%' AND e.path NOT LIKE '/apis/%/%/%')
 ), resources AS (
  SELECT iif(gv='v1','',substr(gv,1,instr(gv,'/')-1)) AS g,substr(gv,instr(gv,'/')+1) AS v,
   a.name,a.doc,a.gv FROM entries a WHERE instr(name,'/')=0
 ), versions AS (
  SELECT g,v,json_group_array(json_object(
    'resource',r.name,'responseKind',json_object('group',g,'version',v,'kind',r.doc->>'$.kind'),
    'scope',iif(r.doc->>'$.namespaced','Namespaced','Cluster'),
    'shortNames',json(r.doc->'$.shortNames'),
    'singularResource',coalesce((SELECT o.doc->>'$.spec.names.singular' FROM objects o
      WHERE o.resource='customresourcedefinitions' AND o.name=r.name||'.'||g),lower(r.doc->>'$.kind')),
    'verbs',json(r.doc->'$.verbs'),
    'subresources',json((SELECT json_group_array(json_object(
      'subresource',substr(a.name,instr(a.name,'/')+1),
      'responseKind',json_object('group',g,'version',v,'kind',a.doc->>'$.kind'),
      'verbs',json(a.doc->'$.verbs')) ORDER BY a.name)
      FROM entries a WHERE a.gv=r.gv AND substr(a.name,1,instr(a.name,'/')-1)=r.name))
   ) ORDER BY r.name) AS resources FROM resources r GROUP BY g,v
 ), api_groups AS (
  SELECT g,json_object('metadata',json_object('name',g),
   'versions',json_group_array(json_object('version',v,'freshness','Current','resources',json(resources)) ORDER BY v DESC)) AS doc
  FROM versions GROUP BY g
 )
 SELECT iif(g='','/api','/apis') AS path,json_object('kind','APIGroupDiscoveryList',
  'apiVersion','apidiscovery.k8s.io/v2','metadata',json_object(),
  'items',json_group_array(json(doc) ORDER BY g)) AS response FROM api_groups GROUP BY g='';

-- Recompute the discovery documents only on schema changes and at bootstrap.
CREATE TEMP TABLE refresh_discovery(id);
CREATE TEMP TRIGGER publish_versions AFTER INSERT ON refresh_discovery BEGIN
 DELETE FROM refresh_discovery;
 DELETE FROM discovery_cache;
 DELETE FROM custom_versions;
 INSERT INTO custom_versions SELECT * FROM served;
 DELETE FROM types WHERE instr(resource,'.');
 INSERT INTO types SELECT resource,kind,scoped,version,1 FROM custom_versions;
 DELETE FROM watchable WHERE instr(resource,'.');
 INSERT INTO watchable SELECT DISTINCT resource FROM custom_versions;
 DELETE FROM endpoints WHERE path LIKE '/openapi/%';
 INSERT INTO endpoints SELECT * FROM openapi_documents;
 DELETE FROM endpoints WHERE path='/apis' OR path LIKE '/apis/%' OR path='/api/v1';
 INSERT INTO endpoints SELECT '/apis',json_object('kind','APIGroupList','apiVersion','v1',
  'groups',json_group_array(json(doc))) FROM groups;
 INSERT INTO endpoints SELECT '/apis/'||name,json_set(doc,'$.kind','APIGroup','$.apiVersion','v1') FROM groups;
 INSERT INTO endpoints SELECT iif(version='v1','/api/','/apis/')||version,
  json_object('kind','APIResourceList','apiVersion','v1','groupVersion',version,
  'resources',json_group_array(json_object('name',iif(instr(resource,'.'),substr(resource,1,instr(resource,'.')-1),resource),
  'kind',kind,'namespaced',json(iif(scoped,'true','false')),
  'shortNames',json(CASE resource
    WHEN 'namespaces' THEN '["ns"]' WHEN 'nodes' THEN '["no"]'
    WHEN 'pods' THEN '["po"]' WHEN 'services' THEN '["svc"]'
    WHEN 'configmaps' THEN '["cm"]' WHEN 'serviceaccounts' THEN '["sa"]'
    WHEN 'deployments' THEN '["deploy"]' WHEN 'replicasets' THEN '["rs"]'
    WHEN 'statefulsets' THEN '["sts"]' WHEN 'daemonsets' THEN '["ds"]'
    WHEN 'persistentvolumes' THEN '["pv"]' WHEN 'persistentvolumeclaims' THEN '["pvc"]'
    WHEN 'events' THEN '["ev"]' WHEN 'networkpolicies' THEN '["netpol"]'
    WHEN 'ingresses' THEN '["ing"]' WHEN 'customresourcedefinitions' THEN '["crd","crds"]'
    ELSE '[]' END),
  'verbs',json(CASE
  WHEN instr(resource,'/') THEN '["get","patch","update"]'
  WHEN resource IN ('tokenreviews','selfsubjectaccessreviews') THEN '["create"]'
  WHEN resource IN watchable THEN '["get","list","watch","create","update","patch","delete"]'
  ELSE iif(writable,'["get","list","create","update","patch","delete"]','["get","list"]') END))))
  FROM (
    SELECT * FROM types
    UNION ALL SELECT resource||'/status',kind,scoped,version,1 FROM types WHERE resource IN status_resources
    UNION ALL SELECT plural||'/status',kind,scoped,version,1 FROM custom_versions WHERE has_status
    UNION ALL SELECT resource||'/approval',kind,scoped,version,1 FROM types WHERE resource='certificatesigningrequests'
  ) GROUP BY version;
END;
INSERT INTO refresh_discovery VALUES(1);

-- Register the API groups implemented in this process. No remote service
-- is implied and no external aggregation backend is contacted.
INSERT OR IGNORE INTO objects
 SELECT 'apiservices','',v||'.'||g,json_object('apiVersion','apiregistration.k8s.io/v1','kind','APIService',
  'metadata',json_object('name',v||'.'||g,'uid',uuid_v4(),'resourceVersion',cast(rv AS TEXT)),
  'spec',json_object('group',g,'version',v,'groupPriorityMinimum',1000,'versionPriority',100),
  'status',json('{"conditions":[{"type":"Available","status":"True","reason":"Local"}]}'))
 FROM (SELECT DISTINCT iif(version='v1','',substr(version,1,instr(version,'/')-1)) AS g,
   substr(version,instr(version,'/')+1) AS v FROM types WHERE instr(resource,'.')=0),revision;

-- Walk declared object properties and array items together with their values.
-- Do not interpret user-supplied keys as SQL or as JSON path expressions.
CREATE TEMP VIEW schema_nodes AS
 WITH RECURSIVE nodes(path,location,body,schema,strict,omit) AS (
  SELECT '','$',iif(method=256,json_patch(prior,payload),payload),spec,instr(query,'fieldValidation=Strict'),0
  FROM operation JOIN custom_versions USING(resource,version)
  WHERE code<300 AND method IN(2,8,256) AND spec IS NOT NULL
  UNION ALL
  SELECT CASE WHEN typeof(child.key)='integer' THEN n.path||'['||child.key||']'
    ELSE iif(n.path='','',n.path||'.')||child.key END,
    n.location||iif(typeof(child.key)='integer','['||child.key||']','.'||json_quote(child.key)),
    CASE child.type WHEN 'object' THEN child.value WHEN 'array' THEN child.value
      WHEN 'true' THEN 'true' WHEN 'false' THEN 'false' ELSE json_quote(child.value) END,
    CASE WHEN typeof(child.key)='integer' THEN n.schema->'$.items'
         ELSE coalesce(prop.value,n.schema->'$.additionalProperties') END,n.strict,
    child.type='null' AND prop.key IS NOT NULL AND NOT coalesce(prop.value->>'$.nullable',0)
    AND NOT EXISTS(SELECT 1 FROM json_each(n.schema,'$.required') WHERE value=child.key)
  FROM nodes n JOIN json_each(n.body) child
  LEFT JOIN json_each(n.schema,'$.properties') prop ON prop.key=child.key
  WHERE json_type(n.body) IN ('array','object') AND json_type(n.schema)='object'
   AND (n.path<>'' OR child.key NOT IN ('apiVersion','kind','metadata'))
   AND (prop.key IS NOT NULL OR coalesce(n.schema->>'$."x-kubernetes-preserve-unknown-fields"',0)=0)
 ) SELECT * FROM nodes;

CREATE TEMP VIEW pruned_object AS
 WITH RECURSIVE unwanted AS (
  SELECT location,row_number() OVER (ORDER BY location) AS idx FROM schema_nodes WHERE schema IS NULL OR omit
 ), pruned(idx,doc) AS (
  SELECT 0,iif(method=256,json_patch(prior,payload),payload) FROM operation
  UNION ALL SELECT u.idx,json_remove(p.doc,u.location) FROM pruned p JOIN unwanted u ON u.idx=p.idx+1
 )
 SELECT doc FROM pruned WHERE idx=(SELECT count(*) FROM unwanted) AND idx>0;

CREATE TEMP VIEW schema_errors AS
 WITH nodes AS (SELECT * FROM schema_nodes WHERE NOT omit), errors AS (
  SELECT 400 AS code,'unknown field '||json_quote(path) AS message FROM nodes WHERE schema IS NULL AND strict
  UNION ALL
  SELECT 422,iif(n.path='','',n.path||'.')||req.value||': Required value'
  FROM nodes n,json_each(n.schema,'$.required') req WHERE json_type(body)='object'
   AND NOT EXISTS(SELECT 1 FROM json_each(body) k WHERE k.key=req.value)
  UNION ALL
  SELECT 422,path||': Unsupported value: '||body FROM nodes WHERE json_array_length(schema,'$.enum')>0
   AND NOT EXISTS(SELECT 1 FROM json_each(schema,'$.enum') WHERE value IS json_extract(body,'$'))
  UNION ALL
  SELECT 422,path||': expected '||(schema->>'$.type') FROM nodes WHERE schema->>'$.type'<>json_type(body)
   AND NOT (schema->>'$.type'='string' AND json_type(body)='text')
   AND NOT (schema->>'$.type'='boolean' AND json_type(body) IN ('true','false'))
   AND NOT (schema->>'$.type'='number' AND json_type(body) IN ('integer','real'))
   AND NOT (json_type(body)='null' AND coalesce(schema->>'$.nullable',0))
 )
 SELECT code,message FROM errors LIMIT 1;
