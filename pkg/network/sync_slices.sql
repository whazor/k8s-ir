INSERT INTO service_refresh SELECT 1 WHERE
 EXISTS(SELECT 1 FROM objects WHERE resource='services' AND json_type(doc,'$.spec.selector')='object')
 OR EXISTS(SELECT 1 FROM objects WHERE resource='endpointslices'
   AND doc->>'$.metadata.labels."endpointslice.kubernetes.io/managed-by"'='endpointslice-controller.k8s.io')
 OR EXISTS(SELECT 1 FROM objects WHERE resource='endpoints'
   AND doc->>'$.metadata.labels."endpoints.kubernetes.io/managed-by"'='endpoint-controller');
