CREATE TEMP TABLE review(uid,op,resource,ns,name,api_group,version,kind,candidate,prior,error,message);
CREATE TEMP TABLE hook_calls(kind,hook);
CREATE TEMP TABLE hook_result(reply);

-- Each request sees only hooks matching its resource, verb and selectors.
-- Run mutators in configuration order, then validators on the final object.
CREATE TEMP VIEW matching_hooks AS
 SELECT c.resource AS kind,h.value AS hook
 FROM review r JOIN objects c ON c.resource IN ('mutatingwebhookconfigurations','validatingwebhookconfigurations')
 JOIN json_each(c.doc,'$.webhooks') h
 LEFT JOIN objects n ON n.resource='namespaces' AND n.name=r.ns
 WHERE EXISTS(
  SELECT 1 FROM json_each(h.value,'$.rules') entry
  WHERE EXISTS(SELECT 1 FROM json_each(entry.value,'$.operations') WHERE value IN ('*',r.op))
   AND EXISTS(SELECT 1 FROM json_each(entry.value,'$.apiGroups') WHERE value IN ('*',r.api_group))
   AND EXISTS(SELECT 1 FROM json_each(entry.value,'$.apiVersions') WHERE value IN ('*',r.version))
   AND EXISTS(SELECT 1 FROM json_each(entry.value,'$.resources') WHERE CASE WHEN r.op='CONNECT'
    THEN value IN ('*/*','*/'||(SELECT sub FROM route),r.resource||'/*',r.resource||'/'||(SELECT sub FROM route))
    ELSE value IN ('*','*/*',r.resource) END)
   AND coalesce(entry.value->>'$.scope','*') IN ('*',iif(r.ns='','Cluster','Namespaced')))
 AND NOT EXISTS(SELECT 1 FROM json_each(h.value,'$.namespaceSelector.matchLabels') s
   WHERE NOT EXISTS(SELECT 1 FROM json_each(iif(r.resource='namespaces',coalesce(r.candidate,r.prior),n.doc),'$.metadata.labels') l
      WHERE l.key=s.key AND l.value=s.value))
 AND NOT EXISTS(SELECT 1 FROM json_each(h.value,'$.objectSelector.matchLabels') s
   WHERE NOT EXISTS(SELECT 1 FROM json_each(coalesce(r.candidate,r.prior),'$.metadata.labels') l
      WHERE l.key=s.key AND l.value=s.value))
 AND NOT EXISTS(SELECT 1 FROM json_each(h.value,'$.namespaceSelector.matchExpressions') expr
   LEFT JOIN json_each(iif(r.resource='namespaces',coalesce(r.candidate,r.prior),n.doc),'$.metadata.labels') label ON label.key=expr.value->>'$.key'
   WHERE NOT CASE expr.value->>'$.operator'
     WHEN 'Exists' THEN label.key IS NOT NULL
     WHEN 'DoesNotExist' THEN label.key IS NULL
     WHEN 'In' THEN EXISTS(SELECT 1 FROM json_each(expr.value,'$.values') WHERE value=label.value)
     WHEN 'NotIn' THEN NOT EXISTS(SELECT 1 FROM json_each(expr.value,'$.values') WHERE value=label.value)
     ELSE 0 END)
 AND NOT EXISTS(SELECT 1 FROM json_each(h.value,'$.objectSelector.matchExpressions') expr
   LEFT JOIN json_each(coalesce(r.candidate,r.prior),'$.metadata.labels') label ON label.key=expr.value->>'$.key'
   WHERE NOT CASE expr.value->>'$.operator'
     WHEN 'Exists' THEN label.key IS NOT NULL
     WHEN 'DoesNotExist' THEN label.key IS NULL
     WHEN 'In' THEN EXISTS(SELECT 1 FROM json_each(expr.value,'$.values') WHERE value=label.value)
     WHEN 'NotIn' THEN NOT EXISTS(SELECT 1 FROM json_each(expr.value,'$.values') WHERE value=label.value)
     ELSE 0 END)
 AND NOT EXISTS(SELECT 1 FROM json_each(h.value,'$.matchConditions') test
   WHERE NOT EXISTS(SELECT 1 FROM predicates p WHERE p.source=test.value->>'$.expression' AND
    (p.literal=CASE p.lhs WHEN 'request.operation' THEN r.op
      WHEN 'request.namespace' THEN r.ns WHEN 'request.name' THEN r.name
      WHEN 'object.metadata.namespace' THEN r.candidate->>'$.metadata.namespace'
      WHEN 'object.metadata.name' THEN r.candidate->>'$.metadata.name' END)=(p.op='==')))
 ORDER BY c.resource,c.name,h.key;

CREATE TEMP VIEW admission_body AS
 SELECT json_object('apiVersion','admission.k8s.io/v1','kind','AdmissionReview','request',json_object(
 'uid',uid,'operation',op,'subResource',coalesce((SELECT sub FROM route),''),'name',name,'namespace',ns,
 'kind',json_object('group',api_group,'version',version,'kind',kind),
 'resource',json_object('group',api_group,'version',version,'resource',resource),
 'object',json(candidate),'oldObject',json(prior),'dryRun',json(iif(instr('&'||(SELECT query FROM route)||'&','&dryRun=All&'),'true','false')))) AS body
 FROM review;

CREATE TEMP VIEW destinations AS
 WITH services AS (
  SELECT hook,hook->>'$.clientConfig.service.name' AS service,hook->>'$.clientConfig.service.namespace' AS ns,
   coalesce(hook->>'$.clientConfig.service.port',443) AS port,
   coalesce(hook->>'$.clientConfig.service.path','/') AS path,
   max(1,min(30,cast(coalesce(hook->>'$.timeoutSeconds',10) AS INTEGER))) AS timeout
  FROM hook_calls
 )
 SELECT *,service||'.'||ns||'.svc' AS host,path||'?timeout='||timeout||'s' AS target_path FROM services
 WHERE path LIKE '/%' AND path NOT GLOB '*[^a-zA-Z0-9/_.~-]*';
CREATE TEMP TRIGGER invoke AFTER INSERT ON hook_calls WHEN (SELECT error FROM review) IS NULL BEGIN
 DELETE FROM hook_result;
 INSERT INTO hook_result
 SELECT admission_post('10.42.0.'||s.slot,s.target,d.host,d.target_path,decode64(new.hook->>'$.clientConfig.caBundle'),
    (SELECT body FROM admission_body),d.timeout)
 FROM service_members s JOIN destinations d USING(service,ns,port)
 WHERE d.hook=new.hook AND s.ready AND s.protocol='TCP'
   AND EXISTS(SELECT 1 FROM json_each(new.hook,'$.admissionReviewVersions') WHERE value='v1')
 ORDER BY random() LIMIT 1;
 UPDATE review SET error=500,message='failed calling webhook "'||(new.hook->>'$.name')||'": POST https://'||
  d.host||':'||d.port||d.target_path||': context deadline exceeded'
 FROM destinations d WHERE d.hook=new.hook AND EXISTS(SELECT 1 FROM hook_result WHERE reply=504)
  AND new.hook->>'$.failurePolicy' IS NOT 'Ignore';
 DELETE FROM hook_result WHERE NOT json_valid(reply);
 DELETE FROM hook_result WHERE reply->>'$.response.uid' IS NOT (SELECT uid FROM review)
   OR json_type(reply,'$.response.allowed') IS NULL OR json_type(reply,'$.response.allowed') NOT IN ('true','false');
 UPDATE review SET error=500,message='failed calling webhook "'||(new.hook->>'$.name')||'"'
 WHERE error IS NULL AND NOT EXISTS(SELECT 1 FROM hook_result) AND new.hook->>'$.failurePolicy' IS NOT 'Ignore';
 UPDATE review SET error=403,message='admission webhook "'||(new.hook->>'$.name')||'" denied the request: '||
  coalesce(nullif(reply->>'$.response.status.message',''),reply->>'$.response.status.reason','request denied')
 FROM hook_result WHERE reply->>'$.response.allowed'=0;
 DELETE FROM patch_input;
 INSERT INTO patch_input SELECT candidate,decode64(reply->>'$.response.patch') FROM review,hook_result
 WHERE review.error IS NULL AND new.kind='mutatingwebhookconfigurations'
 AND reply->>'$.response.patchType'='JSONPatch' AND reply->>'$.response.patch' IS NOT NULL;
 UPDATE review SET candidate=CASE WHEN json_valid((SELECT patch FROM patch_input))
   THEN (SELECT doc FROM patched) END WHERE EXISTS(SELECT 1 FROM patch_input);
 UPDATE review SET error=500,message='invalid webhook patch' WHERE candidate IS NULL AND op<>'DELETE' AND error IS NULL;
END;
