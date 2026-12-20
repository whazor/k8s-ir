-- Both dataplanes and the discovery API consume the same selector join.
CREATE TEMP VIEW service_members AS
 WITH live AS MATERIALIZED (
  SELECT DISTINCT ns,slot,name,doc FROM objects JOIN tasks ON uid=doc->>'$.metadata.uid'
  -- A Pod keeps its IP during container backoff. Preserve its endpoint
  -- and let readiness control publication and routing independently.
  WHERE resource='pods' AND (pid>0 OR cid IN (SELECT cid FROM restart_queue))
   AND exit_code IS NULL AND slot IS NOT NULL
 )
 SELECT s.ns,s.name AS service,v.slot AS vip,sp.key AS ordinal,coalesce(sp.value->>'$.protocol','TCP') AS protocol,
  sp.value->>'$.port' AS port,coalesce(sp.value->>'$.name','') AS port_name,
  CASE WHEN json_type(sp.value,'$.targetPort')='text' THEN
   (SELECT port.value->>'$.containerPort' FROM json_each(p.doc,'$.spec.containers') c,json_each(c.value,'$.ports') port
    WHERE port.value->>'$.name'=sp.value->>'$.targetPort' AND coalesce(port.value->>'$.protocol','TCP')=coalesce(sp.value->>'$.protocol','TCP') LIMIT 1)
   ELSE coalesce(nullif(sp.value->>'$.targetPort',0),sp.value->>'$.port') END AS target,
  p.slot,p.name,p.doc->>'$.metadata.uid' AS uid,
  CASE WHEN p.doc->>'$.spec.subdomain'=s.name THEN nullif(p.doc->>'$.spec.hostname','') END AS hostname,
  coalesce(s.doc->>'$.spec.publishNotReadyAddresses',0) AS publish_unready,
  EXISTS(SELECT 1 FROM json_each(p.doc,'$.status.conditions') c
    WHERE c.value->>'$.type'='Ready' AND c.value->>'$.status'='True') AS ready
 FROM objects s LEFT JOIN service_ips v ON s.doc->>'$.spec.clusterIP'=v.ip
 JOIN live p ON s.ns=p.ns LEFT JOIN json_each(s.doc,'$.spec.ports') sp
 WHERE s.resource='services' AND (v.ip IS NOT NULL OR s.doc->>'$.spec.clusterIP'='None')
 AND json_type(s.doc,'$.spec.selector')='object'
 AND EXISTS(SELECT 1 FROM json_each(s.doc,'$.spec.selector'))
 AND NOT EXISTS(SELECT 1 FROM json_each(s.doc,'$.spec.selector') selector
    WHERE NOT EXISTS(SELECT 1 FROM json_each(p.doc,'$.metadata.labels') label
     WHERE label.key=selector.key AND label.value=selector.value));

CREATE TEMP VIEW service_slices AS
 WITH backends AS (
  SELECT ns,service,slot,name,uid,hostname,ready,publish_unready,
   json_group_array(json_object('name',port_name,'protocol',protocol,'port',target)
     ORDER BY ordinal) FILTER(WHERE target IS NOT NULL) AS ports
  FROM service_members WHERE target IS NOT NULL OR port IS NULL GROUP BY ns,service,slot
 ), members AS (
  SELECT ns,service,ports,family,row_number() OVER(PARTITION BY ns,service,family ORDER BY ports) AS idx,
   json_group_array(json_patch(json_object(
   'addresses',json_array(iif(family='IPv6',printf('fd42::%x',slot),'10.42.0.'||slot)),'nodeName','local',
   'conditions',json_object('ready',json(iif(ready OR publish_unready,'true','false')),'serving',json(iif(ready,'true','false')),
                            'terminating',json('false')),
   'targetRef',json_object('kind','Pod','namespace',ns,'name',name,'uid',uid)),json_object('hostname',hostname)) ORDER BY slot) AS endpoints
  FROM backends CROSS JOIN (SELECT 'IPv4' AS family UNION ALL SELECT 'IPv6') GROUP BY ns,service,ports,family
 )
 SELECT s.ns,s.name AS service,f.value AS family,f.key AS family_index,s.name||'-'||substr(s.doc->>'$.metadata.uid',1,8)||
   iif(f.key=1,'-alt','')||iif(m.idx>1,'-'||m.idx,'') AS name,
  s.doc->>'$.metadata.uid' AS owner,coalesce(m.endpoints,'[]') AS endpoints,
  coalesce(m.ports,'[]') AS ports
 FROM objects s JOIN json_each(coalesce(s.doc->'$.spec.ipFamilies','["IPv4"]')) f
 LEFT JOIN members m ON m.ns=s.ns AND m.service=s.name AND m.family=f.value
 WHERE s.resource='services' AND EXISTS(SELECT 1 FROM json_each(s.doc,'$.spec.selector'))
 AND (s.doc->>'$.spec.clusterIP'='None' OR s.doc->>'$.spec.clusterIP' IN (SELECT ip FROM service_ips));

CREATE TEMP VIEW service_subsets AS
 WITH parts AS (
  SELECT s.ns,s.service,s.ports,
    json_object('ip',item.value->>'$.addresses[0]','nodeName','local',
                'targetRef',json(item.value->'$.targetRef')) AS addr,
    item.value->>'$.conditions.ready' AS ready
  FROM service_slices s,json_each(s.endpoints) item WHERE s.family_index=0
 ), grouped AS (
  SELECT ns,service,json_object('ports',json(ports),
   'addresses',json_group_array(json(addr) ORDER BY addr) FILTER(WHERE ready),
   'notReadyAddresses',json_group_array(json(addr) ORDER BY addr) FILTER(WHERE NOT ready)) AS subset
  FROM parts GROUP BY ns,service,ports
 )
 SELECT s.ns,s.service,s.owner,coalesce((SELECT json_group_array(json(subset)) FROM grouped g
   WHERE g.ns=s.ns AND g.service=s.service),'[]') AS subsets
 FROM service_slices s GROUP BY s.ns,s.service;

CREATE TEMP VIEW service_refresh AS SELECT 1 AS changed WHERE false;
CREATE TEMP TRIGGER publish_slices INSTEAD OF INSERT ON service_refresh BEGIN
 DELETE FROM objects WHERE resource='endpointslices'
  AND doc->>'$.metadata.labels."endpointslice.kubernetes.io/managed-by"'='endpointslice-controller.k8s.io'
  AND NOT EXISTS(SELECT 1 FROM service_slices s WHERE s.ns=objects.ns AND s.name=objects.name);
 INSERT INTO objects SELECT 'endpointslices',s.ns,s.name,json_object(
   'kind','EndpointSlice','apiVersion','discovery.k8s.io/v1','addressType',s.family,
   'metadata',json_object('namespace',s.ns,'name',s.name,'resourceVersion',cast(rv AS TEXT),
     'uid',uuid_v4(),'creationTimestamp',strftime('%FT%TZ','now'),
     'labels',json_object('kubernetes.io/service-name',s.service,'endpointslice.kubernetes.io/managed-by','endpointslice-controller.k8s.io'),
     'ownerReferences',json_array(json_object('apiVersion','v1','kind','Service','name',s.service,
        'uid',s.owner,'controller',json('true')))),
   'ports',json(s.ports),'endpoints',json(s.endpoints))
 FROM service_slices s CROSS JOIN revision WHERE true
 ON CONFLICT(resource,ns,name) DO UPDATE SET doc=json_set(excluded.doc,
  '$.metadata.uid',objects.doc->>'$.metadata.uid',
  '$.metadata.creationTimestamp',objects.doc->>'$.metadata.creationTimestamp')
 WHERE objects.doc->>'$.metadata.labels."endpointslice.kubernetes.io/managed-by"'='endpointslice-controller.k8s.io'
 AND (objects.doc->>'$.addressType' IS NOT excluded.doc->>'$.addressType' OR objects.doc->'$.endpoints' IS NOT excluded.doc->'$.endpoints' OR objects.doc->'$.ports' IS NOT excluded.doc->'$.ports');
 DELETE FROM objects WHERE resource='endpoints'
  AND doc->>'$.metadata.labels."endpoints.kubernetes.io/managed-by"'='endpoint-controller'
  AND NOT EXISTS(SELECT 1 FROM service_slices s WHERE s.ns=objects.ns AND s.service=objects.name);
 INSERT INTO objects SELECT 'endpoints',s.ns,s.service,json_object(
   'kind','Endpoints','apiVersion','v1','subsets',json(s.subsets),
   'metadata',json_object('namespace',s.ns,'name',s.service,'uid',uuid_v4(),
    'creationTimestamp',strftime('%FT%TZ','now'),'resourceVersion',cast(rv AS TEXT),
    'labels',json_object('endpoints.kubernetes.io/managed-by','endpoint-controller')))
 FROM service_subsets s CROSS JOIN revision WHERE true
 ON CONFLICT(resource,ns,name) DO UPDATE SET doc=json_set(excluded.doc,
  '$.metadata.uid',objects.doc->>'$.metadata.uid',
  '$.metadata.creationTimestamp',objects.doc->>'$.metadata.creationTimestamp')
 WHERE objects.doc->>'$.metadata.labels."endpoints.kubernetes.io/managed-by"'='endpoint-controller'
 AND objects.doc->'$.subsets' IS NOT excluded.doc->'$.subsets';
END;
