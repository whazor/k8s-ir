-- Resolve the current ClusterIP on each request. The Service listener tracks ready Pods.
SELECT v.ip FROM objects s JOIN json_each(s.doc,'$.spec.clusterIPs') addr
 JOIN service_ips v ON v.ip=addr.value
 JOIN json_each(s.doc,'$.spec.ports') p
 WHERE s.resource='services' AND s.ns=?1 AND s.name=?2 AND v.family='IPv4'
 AND p.value->>'$.port'=?3 AND coalesce(p.value->>'$.protocol','TCP')='TCP';
