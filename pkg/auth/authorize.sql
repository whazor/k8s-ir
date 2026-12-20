WITH identity AS (SELECT principal FROM tokens WHERE token=?1),
 incoming AS (
 SELECT route.*,CASE WHEN ver='v1' THEN '' ELSE substr(ver,1,instr(ver,'/')-1) END AS api_group,
 resource||coalesce('/'||sub,'') AS target,
 CASE method WHEN 1 THEN CASE
   WHEN instr('&'||query||'&','&watch=true&') THEN 'watch'
   WHEN item IS NULL THEN 'list' ELSE 'get' END
 WHEN 2 THEN 'create' WHEN 8 THEN 'update' WHEN 256 THEN 'patch'
 WHEN 16 THEN iif(item IS NULL,'deletecollection','delete') END AS verb
 FROM route
 ), request AS (
 SELECT path,ns,CASE WHEN item IS NULL AND verb IN ('list','watch') THEN (SELECT wanted FROM options) ELSE item END AS item,api_group,target,verb,0 AS reviewing FROM incoming
 WHERE NOT(method=2 AND path='/apis/authorization.k8s.io/v1/selfsubjectaccessreviews')
 UNION ALL
 SELECT payload->>'$.spec.nonResourceAttributes.path',coalesce(payload->>'$.spec.resourceAttributes.namespace',''),
   payload->>'$.spec.resourceAttributes.name',coalesce(payload->>'$.spec.resourceAttributes.group',''),
   (payload->>'$.spec.resourceAttributes.resource')||coalesce('/'||nullif(payload->>'$.spec.resourceAttributes.subresource',''),''),
   coalesce(payload->>'$.spec.resourceAttributes.verb',payload->>'$.spec.nonResourceAttributes.verb'),1
 FROM incoming WHERE method=2 AND path='/apis/authorization.k8s.io/v1/selfsubjectaccessreviews'
 ), grants AS (
 SELECT rules.value AS rule FROM request q,identity i
 JOIN objects b ON (b.resource='rolebindings' AND b.ns=q.ns AND q.ns<>'')
                  OR b.resource='clusterrolebindings'
 JOIN json_each(b.doc,'$.subjects') subject
  ON (subject.value->>'$.kind'='User' AND subject.value->>'$.name'=i.principal)
  OR (subject.value->>'$.kind'='ServiceAccount' AND i.principal='system:serviceaccount:'||
      coalesce(nullif(subject.value->>'$.namespace',''),b.ns)||':'||(subject.value->>'$.name'))
 JOIN objects r ON r.name=b.doc->>'$.roleRef.name'
  AND ((r.resource='roles' AND b.resource='rolebindings' AND r.ns=b.ns AND b.doc->>'$.roleRef.kind'='Role')
   OR (r.resource='clusterroles' AND b.doc->>'$.roleRef.kind'='ClusterRole'))
 JOIN json_each(r.doc,'$.rules') rules
), decision AS (
SELECT reviewing,CASE
 WHEN NOT EXISTS(SELECT 1 FROM identity) THEN 401
 WHEN (SELECT principal FROM identity)='system:admin' THEN 200
 WHEN verb IN ('get','list') AND path IN (SELECT path FROM endpoints) THEN 200
 -- Only the bootstrap administrator can delegate access.
 WHEN (api_group IN ('rbac.authorization.k8s.io','admissionregistration.k8s.io','cilium.io')
    OR (api_group='networking.k8s.io' AND target='networkpolicies')) AND verb NOT IN ('get','list','watch') THEN 403
 WHEN EXISTS(SELECT 1 FROM grants
   WHERE EXISTS(SELECT 1 FROM json_each(rule,'$.verbs') WHERE value IN ('*',verb))
   AND EXISTS(SELECT 1 FROM json_each(rule,'$.apiGroups') WHERE value IN ('*',api_group))
   AND EXISTS(SELECT 1 FROM json_each(rule,'$.resources') WHERE value IN ('*',target))
   AND (coalesce(json_array_length(rule,'$.resourceNames'),0)=0
       OR item IN (SELECT value FROM json_each(rule,'$.resourceNames')))) THEN 200
 ELSE 403 END AS status FROM request
)
INSERT OR REPLACE INTO access_result SELECT 1,iif(reviewing AND status<>401,200,status),status=200,(SELECT principal FROM identity)
 FROM decision RETURNING code;
