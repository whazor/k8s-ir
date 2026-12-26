-- Reserve slots zero and one for the network and control plane. Both
-- address families share a slot. Build and index this fixed pool once.
CREATE TEMP TABLE service_ips(slot INTEGER NOT NULL, ip TEXT PRIMARY KEY, family TEXT NOT NULL,
 UNIQUE(family,slot)) WITHOUT ROWID;
INSERT INTO service_ips
 WITH RECURSIVE pool(slot) AS (VALUES(2) UNION ALL SELECT slot+1 FROM pool WHERE slot<254)
 SELECT slot,'10.43.0.'||slot,'IPv4' FROM pool
 UNION ALL SELECT slot,printf('fd43::%x',slot),'IPv6' FROM pool;
CREATE TEMP VIEW service_candidate AS
 WITH proposed AS (
  SELECT CASE WHEN method=256 THEN json_patch(prior,payload) ELSE payload END AS doc,
         prior->>'$.spec.clusterIP' AS previous
  FROM operation WHERE resource='services' AND method IN (2,8,256) AND code<300
   AND EXISTS(SELECT 1 FROM connected)
 )
 SELECT doc,previous,coalesce(nullif(doc->>'$.spec.clusterIP',''),previous,
   (SELECT ip FROM service_ips WHERE family=coalesce(doc->>'$.spec.ipFamilies[0]','IPv4') AND slot NOT IN (
    SELECT used.slot FROM objects o JOIN service_ips used ON used.ip=o.doc->>'$.spec.clusterIP'
    WHERE o.resource='services') ORDER BY slot LIMIT 1)) AS address
 FROM proposed WHERE doc->>'$.spec.type' IS NOT 'ExternalName';
