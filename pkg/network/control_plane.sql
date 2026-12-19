-- Both addresses are backed by listeners in the private network namespace.
BEGIN;
UPDATE objects SET doc=json_set(doc,'$.spec.clusterIP','10.43.0.1',
 '$.spec.clusterIPs',json_array('10.43.0.1'),'$.spec.type','ClusterIP',
 '$.spec.ports',json('[{"name":"https","port":443,"protocol":"TCP","targetPort":443}]'))
 WHERE resource='services' AND ns='default' AND name='kubernetes';
INSERT OR IGNORE INTO objects SELECT 'endpoints','default','kubernetes',json_object(
 'kind','Endpoints','apiVersion','v1','metadata',json_object('namespace','default','name','kubernetes',
 'uid',uuid_v4(),'resourceVersion',cast(rv AS TEXT)),
 'subsets',json('[{"addresses":[{"ip":"10.42.0.1"}],"ports":[{"name":"https","port":443,"protocol":"TCP"}]}]')) FROM revision;
INSERT OR IGNORE INTO objects SELECT 'endpointslices','default','kubernetes',json_object(
 'kind','EndpointSlice','apiVersion','discovery.k8s.io/v1','addressType','IPv4',
 'metadata',json_object('namespace','default','name','kubernetes','uid',uuid_v4(),'resourceVersion',cast(rv AS TEXT),
  'labels',json_object('kubernetes.io/service-name','kubernetes','endpointslice.kubernetes.io/managed-by','k8s-ir')),
 'ports',json('[{"name":"https","protocol":"TCP","port":443}]'),
 'endpoints',json('[{"addresses":["10.42.0.1"],"conditions":{"ready":true}}]')) FROM revision;
COMMIT;
