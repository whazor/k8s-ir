-- Resolve selectorless Services only through explicit EndpointSlices.
-- Bound manual targets to live local Pod addresses in the same namespace.
SELECT vip,port,target,slot,ordinal FROM service_members
 WHERE target BETWEEN 1 AND 65535 AND vip IS NOT NULL AND (ready OR publish_unready OR NOT EXISTS(SELECT 1 FROM images))
UNION
SELECT v.slot,sp.value->>'$.port',ep.value->>'$.port',t.slot,sp.key
 FROM objects s JOIN service_ips v ON v.ip=s.doc->>'$.spec.clusterIP'
 JOIN objects e ON e.resource='endpointslices' AND e.ns=s.ns
   AND e.doc->>'$.metadata.labels."kubernetes.io/service-name"'=s.name
 JOIN json_each(s.doc,'$.spec.ports') sp
 JOIN json_each(e.doc,'$.ports') ep ON coalesce(ep.value->>'$.name','')=coalesce(sp.value->>'$.name','')
 JOIN json_each(e.doc,'$.endpoints') endpoint
 JOIN objects pod ON pod.resource='pods' AND pod.ns=s.ns
 JOIN tasks t ON t.uid=pod.doc->>'$.metadata.uid' AND t.pid>0 AND t.exit_code IS NULL
   AND endpoint.value->>'$.addresses[0]'='10.42.0.'||t.slot
 WHERE s.resource='services' AND NOT EXISTS(SELECT 1 FROM json_each(s.doc,'$.spec.selector'))
   AND e.doc->>'$.addressType'='IPv4' AND coalesce(ep.value->>'$.protocol','TCP')='TCP'
   AND ep.value->>'$.port' BETWEEN 1 AND 65535
   AND (endpoint.value->>'$.conditions.ready' IS NOT 0 OR s.doc->>'$.spec.publishNotReadyAddresses')
 ORDER BY 1,5,4;
