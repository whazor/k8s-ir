-- Each row is an IPv4 address or a domain name with an optional SRV
-- port. Both transports use this snapshot and the same namespace rules.
WITH source AS (
 SELECT p.ns FROM objects p JOIN tasks t ON t.uid=p.doc->>'$.metadata.uid'
 WHERE p.resource='pods' AND t.slot=?2 AND t.pid>0 AND t.exit_code IS NULL LIMIT 1
), names AS MATERIALIZED (
 SELECT s.name,s.ns,s.name||'.'||s.ns AS short,s.doc->>'$.spec.clusterIP' AS ip,
    s.doc->>'$.spec.externalName' AS alias,s.doc->'$.spec.ports' AS ports,
    iif(s.doc->>'$.spec.clusterIP'='10.43.0.1',1,ips.slot) AS id
 FROM objects s LEFT JOIN service_ips ips ON ips.ip=s.doc->>'$.spec.clusterIP' WHERE s.resource='services'
), headless AS MATERIALIZED (
 SELECT s.name,s.ns,s.short,m.slot,m.target,m.port_name,
   coalesce(m.hostname,'10-42-0-'||m.slot) AS hostname
 FROM names s JOIN service_members m ON s.name=m.service AND s.ns=m.ns
 WHERE s.ip='None' AND (m.ready OR m.publish_unready)
), records(name,ns,short,type,address,target,port) AS (
 SELECT name,ns,short,1,170590208+id,NULL,NULL FROM names WHERE id IS NOT NULL
 UNION ALL
 SELECT name,ns,short,5,NULL,alias,NULL FROM names WHERE alias IS NOT NULL AND ip IS NULL
 UNION ALL
 SELECT name,ns,short,1,170524672+slot,NULL,NULL FROM headless
 UNION ALL
 SELECT hostname||'.'||name,ns,hostname||'.'||short,1,170524672+slot,NULL,NULL FROM headless
 UNION ALL
 SELECT NULL,NULL,id||'.0.43.10.in-addr.arpa',12,NULL,short||'.svc.cluster.local',NULL
 FROM names WHERE id IS NOT NULL AND ?3=12
 UNION ALL
 SELECT '_'||(p.value->>'$.name')||'._tcp.'||s.name,s.ns,
   '_'||(p.value->>'$.name')||'._tcp.'||s.short,33,NULL,s.short||'.svc.cluster.local',p.value->>'$.port'
 FROM names s,json_each(s.ports) p WHERE s.id IS NOT NULL AND p.value->>'$.name'<>'' AND ?3=33
 UNION ALL
 SELECT '_'||port_name||'._tcp.'||name,ns,'_'||port_name||'._tcp.'||short,33,NULL,
   hostname||'.'||short||'.svc.cluster.local',target
 FROM headless WHERE port_name<>'' AND target IS NOT NULL AND ?3=33
)
SELECT DISTINCT address,type,target,port FROM records
 WHERE lower(?1) IN (short,short||'.svc',short||'.svc.cluster.local')
 OR (lower(?1)=name AND ns=(SELECT ns FROM source));
