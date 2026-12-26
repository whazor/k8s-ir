-- Each row is an encoded Pod or Service address or a domain name with an optional SRV
-- port. Both transports use this snapshot and the same namespace rules.
WITH source AS (
 SELECT p.ns FROM objects p JOIN tasks t ON t.uid=p.doc->>'$.metadata.uid'
 WHERE p.resource='pods' AND t.slot=?2 AND t.pid>0 AND t.exit_code IS NULL LIMIT 1
), names AS MATERIALIZED (
 SELECT s.name,s.ns,s.name||'.'||s.ns AS short,s.doc->>'$.spec.clusterIP' AS ip,
    s.doc->>'$.spec.externalName' AS alias,s.doc->'$.spec.ports' AS ports,coalesce(s.doc->'$.spec.ipFamilies','["IPv4"]') AS families,
    iif(s.doc->>'$.spec.clusterIP'='10.43.0.1',1,ips.slot) AS id
 FROM objects s LEFT JOIN service_ips ips ON ips.ip=s.doc->>'$.spec.clusterIP' WHERE s.resource='services'
), headless AS MATERIALIZED (
 SELECT s.name,s.ns,s.short,m.slot,m.target,m.port_name,m.protocol,s.families,
   coalesce(m.hostname,'10-42-0-'||m.slot) AS hostname
 FROM names s JOIN service_members m ON s.name=m.service AND s.ns=m.ns
 WHERE s.ip='None' AND (m.ready OR m.publish_unready)
), srv(name,ns,short,label,proto,destination,port) AS (
 SELECT s.name,s.ns,s.short,p.value->>'$.name',lower(coalesce(p.value->>'$.protocol','TCP')),
   s.short||'.svc.cluster.local',p.value->>'$.port'
 FROM names s,json_each(s.ports) p WHERE s.id IS NOT NULL AND ?3=33
 UNION ALL
 SELECT name,ns,short,port_name,lower(protocol),hostname||'.'||short||'.svc.cluster.local',target
 FROM headless WHERE target IS NOT NULL AND ?3=33
), records(name,ns,short,type,address,target,port) AS (
 SELECT name,ns,short,iif(f.value='IPv6',28,1),170590208+n.id,NULL,NULL FROM names n,json_each(n.families) f WHERE n.id IS NOT NULL
 UNION ALL
 SELECT name,ns,short,5,NULL,alias,NULL FROM names WHERE alias IS NOT NULL AND ip IS NULL
 UNION ALL
 SELECT name,ns,short,iif(f.value='IPv6',28,1),170524672+slot,NULL,NULL FROM headless h,json_each(h.families) f
 UNION ALL
 SELECT hostname||'.'||name,ns,hostname||'.'||short,iif(f.value='IPv6',28,1),170524672+slot,NULL,NULL FROM headless h,json_each(h.families) f
 UNION ALL
 SELECT NULL,NULL,id||'.0.43.10.in-addr.arpa',12,NULL,short||'.svc.cluster.local',NULL
 FROM names WHERE id IS NOT NULL AND ?3=12 AND EXISTS(SELECT 1 FROM json_each(families) WHERE value='IPv4')
 UNION ALL
 -- CoreDNS accepts bare service names and named ports with or without underscores.
 SELECT name,ns,short,33,NULL,destination,port FROM srv
 UNION ALL
 SELECT prefix||name,ns,prefix||short,33,NULL,destination,port
 FROM (SELECT *,marker||label||'.'||marker||proto||'.' AS prefix
       FROM srv CROSS JOIN (SELECT '_' AS marker UNION ALL SELECT '') WHERE label<>'')
)
SELECT * FROM (SELECT DISTINCT address,type,target,port FROM records
 WHERE lower(?1) IN (short,short||'.svc',short||'.svc.cluster.local')
 OR (lower(?1)=name AND ns=(SELECT ns FROM source))) ORDER BY type=?3 DESC;
