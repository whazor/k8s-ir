CREATE TEMP TABLE images(reference TEXT PRIMARY KEY, image TEXT NOT NULL);
CREATE TEMP TABLE pod_logs(uid TEXT PRIMARY KEY, fd INTEGER NOT NULL);
-- The scheduler fills this staging table inside the Pod insertion transaction.
CREATE TEMP TABLE workload(uid PRIMARY KEY,ns,doc,container,slot,image);
CREATE TEMP VIEW image_args AS
 SELECT uid, value AS arg, key AS position, json_array_length(container,'$.command')>0 AS expand FROM workload,
 json_each(CASE WHEN json_array_length(container,'$.command')>0 THEN container->'$.command'
                ELSE image->'$.entrypoint' END)
 UNION ALL
 SELECT uid, value, key+1000000, json_array_length(container,'$.args')>0 FROM workload,
 json_each(CASE WHEN json_array_length(container,'$.args')>0 THEN container->'$.args'
                WHEN coalesce(json_array_length(container,'$.command'),0)=0 THEN image->'$.cmd'
                ELSE '[]' END);

CREATE TEMP VIEW imported_env AS
 SELECT w.uid, f.key AS source, coalesce(f.value->>'$.prefix','')||item.key AS name,
   CASE src.resource WHEN 'secrets' THEN decode64(item.value) ELSE item.value END AS val
 FROM workload w JOIN json_each(w.container,'$.envFrom') f
 JOIN objects src ON src.ns=w.ns AND (
  (src.resource='configmaps' AND src.name=f.value->>'$.configMapRef.name') OR
  (src.resource='secrets' AND src.name=f.value->>'$.secretRef.name'))
 JOIN json_each(src.doc,'$.data') item;

CREATE TEMP VIEW explicit_env AS
 SELECT w.uid, e.key AS source, e.value->>'$.name' AS name,
 CASE
 WHEN e.value->>'$.valueFrom.configMapKeyRef.name' IS NOT NULL THEN
   (SELECT item.value FROM objects src,json_each(src.doc,'$.data') item
    WHERE src.resource='configmaps' AND src.ns=w.ns AND src.name=e.value->>'$.valueFrom.configMapKeyRef.name'
      AND item.key=e.value->>'$.valueFrom.configMapKeyRef.key')
 WHEN e.value->>'$.valueFrom.secretKeyRef.name' IS NOT NULL THEN
   (SELECT decode64(item.value) FROM objects src,json_each(src.doc,'$.data') item
    WHERE src.resource='secrets' AND src.ns=w.ns AND src.name=e.value->>'$.valueFrom.secretKeyRef.name'
      AND item.key=e.value->>'$.valueFrom.secretKeyRef.key')
 WHEN json_type(e.value,'$.valueFrom.resourceFieldRef')='object' THEN
   (SELECT value FROM resource_env r WHERE r.uid=w.uid AND r.position=e.key)
 WHEN e.value->>'$.valueFrom.fieldRef.fieldPath' IS NOT NULL THEN
   CASE e.value->>'$.valueFrom.fieldRef.fieldPath'
    WHEN 'metadata.uid' THEN w.doc->>'$.metadata.uid' WHEN 'metadata.name' THEN w.doc->>'$.metadata.name'
    WHEN 'metadata.namespace' THEN w.ns WHEN 'spec.nodeName' THEN 'local'
    WHEN 'spec.serviceAccountName' THEN coalesce(w.doc->>'$.spec.serviceAccountName','default')
    WHEN 'status.podIP' THEN '10.42.0.'||w.slot WHEN 'status.podIPs' THEN printf('10.42.0.%d,fd42::%x',w.slot,w.slot)
    WHEN 'status.hostIP' THEN '10.42.0.1' WHEN 'status.hostIPs' THEN '10.42.0.1,fd42::1'
    ELSE coalesce((SELECT i.value FROM json_each(w.doc,'$.metadata.annotations') i
         WHERE 'metadata.annotations['''||i.key||''']'=e.value->>'$.valueFrom.fieldRef.fieldPath'),
       (SELECT i.value FROM json_each(w.doc,'$.metadata.labels') i
         WHERE 'metadata.labels['''||i.key||''']'=e.value->>'$.valueFrom.fieldRef.fieldPath'),'') END
 ELSE coalesce(e.value->>'$.value','') END AS val,
 json_type(e.value,'$.value')='text' AS expand
 FROM workload w JOIN json_each(w.container,'$.env') e;

-- Service links are a snapshot at container creation. Explicit env and
-- envFrom entries take precedence over image and Service defaults.
CREATE TEMP VIEW service_env AS
 WITH ports AS (
  SELECT w.uid,upper(replace(s.name,'-','_')) AS prefix,s.doc->>'$.spec.clusterIP' AS ip,
   p.key AS idx,p.value->>'$.port' AS port,upper(replace(p.value->>'$.name','-','_')) AS port_name,
   lower(coalesce(p.value->>'$.protocol','TCP')) AS proto
  FROM workload w JOIN objects s ON s.resource='services'
  JOIN json_each(s.doc,'$.spec.ports') p
  WHERE s.doc->>'$.spec.clusterIP' NOT IN ('None','') AND (
    (s.ns=w.ns AND w.doc->>'$.spec.enableServiceLinks' IS NOT 0)
    OR (s.ns='default' AND s.name='kubernetes' AND s.doc->>'$.spec.clusterIP'='10.43.0.1'))
 ), links AS (
  SELECT *,proto||'://'||iif(instr(ip,':'),'['||ip||']',ip)||':'||port AS url,'_PORT_'||port||'_'||upper(proto) AS stem FROM ports
 )
 SELECT uid,-2 AS source,prefix||key AS name,value AS val
 FROM links,json_each(json_object(
  '_SERVICE_HOST',iif(idx=0,ip,NULL),'_SERVICE_PORT',iif(idx=0,port,NULL),'_PORT',iif(idx=0,url,NULL),
  '_SERVICE_PORT_'||coalesce(port_name,''),iif(port_name<>'',port,NULL),
  stem,url,stem||'_PROTO',proto,stem||'_PORT',port,stem||'_ADDR',ip));

CREATE TEMP VIEW process_env AS
 WITH RECURSIVE sources AS (
 SELECT uid,-1 AS source,substr(value,1,instr(value,'=')-1) AS name,substr(value,instr(value,'=')+1) AS val
 FROM workload, json_each(image,'$.env')
 UNION ALL SELECT * FROM service_env
 UNION ALL SELECT * FROM imported_env
 ), defaults AS (
 SELECT uid,name,val FROM sources WHERE val IS NOT NULL GROUP BY uid,name HAVING max(source) IS NOT NULL
 ), definitions AS MATERIALIZED (SELECT * FROM explicit_env),
 resolved(uid,position,vars) AS (
 SELECT uid,0,(SELECT json_group_object(name,val) FROM defaults d WHERE d.uid=w.uid) FROM workload w
 UNION ALL
 SELECT r.uid,r.position+1,
 CASE WHEN e.val IS NULL THEN r.vars ELSE json_set(r.vars,'$.'||json_quote(e.name),
   CASE WHEN e.expand AND instr(e.val,'$') THEN expand_vars(e.val,r.vars) ELSE e.val END) END
 FROM resolved r JOIN definitions e ON e.uid=r.uid AND e.source=r.position
 )
 SELECT uid,vars FROM resolved GROUP BY uid HAVING max(position) IS NOT NULL;

CREATE TEMP VIEW oci_spec AS
 WITH identity AS (
  SELECT uid,coalesce(container->>'$.securityContext.runAsUser',doc->>'$.spec.securityContext.runAsUser',image->>'$.spec.process.user.uid') AS user_id,
    coalesce(container->>'$.securityContext.runAsGroup',doc->>'$.spec.securityContext.runAsGroup',image->>'$.spec.process.user.gid') AS group_id
  FROM workload
 )
 SELECT w.uid,json_set(image->'$.spec',
  '$.root.readonly',json(coalesce(container->'$.securityContext.readOnlyRootFilesystem','false')),
  '$.process.user.uid',user_id,'$.linux.uidMappings[0].containerID',user_id,
  '$.process.user.gid',group_id,'$.linux.gidMappings[0].containerID',group_id,
  '$.hostname',substr(coalesce(doc->>'$.spec.hostname',doc->>'$.metadata.name'),1,63),
  '$.mounts',json((SELECT json_group_array(json(m)) FROM (
    SELECT value AS m FROM json_each(w.image,'$.spec.mounts') d
    WHERE d.value->>'$.destination' IN ('/etc/resolv.conf','/etc/hosts','/etc/hostname') IS NOT TRUE
       OR NOT EXISTS(SELECT 1 FROM volumes v WHERE v.uid=w.uid AND v.destination=d.value->>'$.destination')
    UNION ALL SELECT mount FROM volume_mounts v WHERE v.uid=w.uid
  ))),
  '$.process.cwd',coalesce(container->>'$.workingDir',image->>'$.spec.process.cwd'),
  '$.process.args',json((SELECT json_group_array(CASE WHEN expand AND instr(arg,'$')
     THEN expand_vars(arg,e.vars) ELSE arg END ORDER BY position) FROM image_args a WHERE a.uid=w.uid)),
  '$.process.env',json((SELECT json_group_array(key||'='||value) FROM json_each(e.vars)))
 ) AS spec FROM workload w JOIN process_env e USING(uid) JOIN identity USING(uid);

-- Downward API resource fields use ceiling division in the requested units.
CREATE TEMP VIEW resource_env AS
 WITH fields AS (
 SELECT w.uid,e.key AS position,e.value->>'$.valueFrom.resourceFieldRef.resource' AS field,
  coalesce(nullif(e.value->>'$.valueFrom.resourceFieldRef.divisor','0'),'1') AS divisor,
  w.container AS c,n.doc->'$.status.allocatable' AS node
 FROM workload w,json_each(w.container,'$.env') e
 JOIN objects n ON n.resource='nodes' AND n.name='local'
 WHERE json_type(e.value,'$.valueFrom.resourceFieldRef')='object'
 UNION ALL
 SELECT v.uid,v.position,v.item->>'$.resourceFieldRef.resource',
  coalesce(nullif(v.item->>'$.resourceFieldRef.divisor','0'),'1'),v.container,n.doc->'$.status.allocatable'
 FROM downward_items v JOIN objects n ON n.resource='nodes' AND n.name='local'
 WHERE json_type(v.item,'$.resourceFieldRef')='object'
 ), raw AS (
 SELECT uid,position,divisor,CASE field
  WHEN 'limits.cpu' THEN coalesce(c->>'$.resources.limits.cpu',node->>'$.cpu')
  WHEN 'requests.cpu' THEN coalesce(c->>'$.resources.requests.cpu',c->>'$.resources.limits.cpu','0')
  WHEN 'limits.memory' THEN coalesce(c->>'$.resources.limits.memory',node->>'$.memory')
  WHEN 'requests.memory' THEN coalesce(c->>'$.resources.requests.memory',c->>'$.resources.limits.memory','0')
 END AS quantity FROM fields
 ), parts AS (
 SELECT uid,position,0 AS denominator,quantity AS value FROM raw UNION ALL
 SELECT uid,position,1,divisor FROM raw
 ), parsed AS (
 SELECT uid,position,denominator,cast(value AS REAL)*CASE
  WHEN substr(value,-2)='Ki' THEN 1024 WHEN substr(value,-2)='Mi' THEN 1048576
  WHEN substr(value,-2)='Gi' THEN 1073741824 WHEN substr(value,-2)='Ti' THEN 1099511627776
  WHEN substr(value,-1)='k' THEN 1000 WHEN substr(value,-1)='M' THEN 1000000
  WHEN substr(value,-1)='G' THEN 1000000000 WHEN substr(value,-1)='m' THEN 0.001
  WHEN substr(value,-1)='u' THEN 1e-6 WHEN substr(value,-1)='n' THEN 1e-9
  ELSE 1 END AS amount FROM parts
 ), ratio AS (
 SELECT uid,position,max(amount) FILTER(WHERE denominator=0)/max(amount) FILTER(WHERE denominator=1) AS v
 FROM parsed GROUP BY uid,position
 )
 SELECT uid,position,cast(v AS INTEGER)+(v>cast(v AS INTEGER)) AS value FROM ratio;

-- Only the operator's catalog can supply a restored directory. Consume
-- each mapping once so a new claim with a reused name starts empty.
CREATE TEMP TABLE restored_claims(claim PRIMARY KEY, source UNIQUE, class);
CREATE TEMP TRIGGER load_restored AFTER INSERT ON images WHEN new.reference IN ('@claims','@browserClaims') BEGIN
 INSERT INTO restored_claims SELECT key,value,iif(new.reference='@browserClaims','k8s-ir-browser','k8s-ir-local')
 FROM json_each(new.image);
 DELETE FROM images WHERE reference=new.reference;
END;
