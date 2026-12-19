-- Reserve slots zero and one for the network and control plane.
CREATE TEMP VIEW service_ips AS
 WITH RECURSIVE pool(slot) AS (VALUES(2) UNION ALL SELECT slot+1 FROM pool WHERE slot<254)
 SELECT slot,'10.43.0.'||slot AS ip FROM pool;
CREATE TEMP VIEW service_candidate AS
 WITH proposed AS (
  SELECT CASE WHEN method=256 THEN json_patch(prior,payload) ELSE payload END AS doc,
         prior->>'$.spec.clusterIP' AS previous
  FROM operation WHERE resource='services' AND method IN (2,8,256) AND code<300
   AND EXISTS(SELECT 1 FROM connected)
 )
 SELECT doc,previous,coalesce(nullif(doc->>'$.spec.clusterIP',''),previous,
   (SELECT ip FROM service_ips WHERE NOT EXISTS(
    SELECT 1 FROM objects WHERE resource='services' AND objects.doc->>'$.spec.clusterIP'=ip) LIMIT 1)) AS address
 FROM proposed WHERE doc->>'$.spec.type' IS NOT 'ExternalName';
