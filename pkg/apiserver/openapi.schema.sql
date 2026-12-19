-- A definition's canonical name reverses its DNS group and appends
-- version and kind. Keep both publication formats tied to the same schema.
CREATE TEMP VIEW published_schemas AS
 WITH names AS (
  SELECT c.*,substr(version,1,instr(version,'/')-1) AS grp,
   substr(version,instr(version,'/')+1) AS ver FROM custom_versions c
 ), kinds AS (
  SELECT *,json_object('group',grp,'version',ver,'kind',kind) AS gvk,
   (SELECT group_concat(value,'.' ORDER BY key DESC) FROM json_each('["'||replace(grp,'.','","')||'"]'))
    ||'.'||ver||'.'||kind AS definition,
   '/apis/'||version||iif(scoped,'/namespaces/{namespace}/','/')||plural AS url
  FROM names
 )
 SELECT version,definition,url,gvk,
  json_patch(coalesce(spec,'{}'),json_object('x-kubernetes-group-version-kind',json_array(json(gvk)),
   'properties',json_object('apiVersion',json_object('type','string','description','APIVersion defines the version of this resource.'),
    'kind',json_object('type','string','description','Kind is the resource type.'),
    'metadata',json_object('type','object','description','Standard object''s metadata.',
     'properties',json_object('name',json_object('type','string'),'namespace',json_object('type','string'),
       'uid',json_object('type','string'),'resourceVersion',json_object('type','string'),
       'creationTimestamp',json_object('type','string','format','date-time','description',
          'CreationTimestamp is a timestamp assigned by the server when it creates an object.')))))) AS schema
 FROM kinds;

CREATE TEMP VIEW openapi_documents AS
 SELECT '/openapi/v2' AS path,json_object('swagger','2.0','info',json_object('title','Kubernetes','version','v1.34.1-ir'),
   'paths',json('{}'),'definitions',json_group_object(definition,
    json_remove(schema,'$."x-kubernetes-preserve-unknown-fields"'))) AS response
 FROM published_schemas
 UNION ALL
 SELECT '/openapi/v3',json_object('paths',json_group_object('apis/'||version,
   json_object('serverRelativeURL','/openapi/v3/apis/'||version||'?hash='||rv)))
 FROM (SELECT DISTINCT version FROM custom_versions),revision
 UNION ALL
 SELECT '/openapi/v3/apis/'||version,json_object('openapi','3.0.0','info',json_object('title','Kubernetes','version',version),
  'components',json_object('schemas',json_group_object(definition,json(schema)) FILTER(WHERE definition IS NOT NULL)),
  'paths',json_group_object(path,json(operations)))
 FROM (
  SELECT version,definition,schema,url AS path,json_object('post',json_object(
   'x-kubernetes-group-version-kind',json(gvk),'parameters',json_array(json_object('name','fieldValidation','in','query','schema',json_object('type','string'))),
   'requestBody',json_object('content',json_object('application/json',json_object('schema',json_object('$ref','#/components/schemas/'||definition)))),
   'responses',json_object('201',json_object('description','Created')))) AS operations
   FROM published_schemas
  UNION ALL
  SELECT version,NULL,NULL,url||'/{name}',json_object(
   'get',json_object('x-kubernetes-group-version-kind',json(gvk),'responses',json_object('200',json_object(
    'description','OK','content',json_object('application/json',json_object('schema',json_object('$ref','#/components/schemas/'||definition)))))),
   'patch',json_object('x-kubernetes-group-version-kind',json(gvk),'parameters',json_array(
    json_object('name','fieldValidation','in','query','schema',json_object('type','string'))),
    'responses',json_object('200',json_object('description','Updated'))))
   FROM published_schemas
 ) GROUP BY version;
