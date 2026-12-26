CREATE TEMP TABLE route(id INTEGER PRIMARY KEY,method,path,query,payload,ver,ns,resource,item,sub,media,metadata_only,aggregated,print_pods);
CREATE TEMP TABLE output(code, body);
CREATE TEMP TABLE types(resource, kind, scoped, version, writable, PRIMARY KEY(resource,version));
INSERT INTO types VALUES
 ('apiservices','APIService',0,'apiregistration.k8s.io/v1',0),
 ('tokenreviews','TokenReview',0,'authentication.k8s.io/v1',0),
 ('selfsubjectaccessreviews','SelfSubjectAccessReview',0,'authorization.k8s.io/v1',0),
 ('horizontalpodautoscalers','HorizontalPodAutoscaler',1,'autoscaling/v1',1),
 ('horizontalpodautoscalers','HorizontalPodAutoscaler',1,'autoscaling/v2',1),
 ('certificatesigningrequests','CertificateSigningRequest',0,'certificates.k8s.io/v1',1),
 ('events','Event',1,'events.k8s.io/v1',1),
 ('networkpolicies','NetworkPolicy',1,'networking.k8s.io/v1',1),
 ('ciliumnetworkpolicies','CiliumNetworkPolicy',1,'cilium.io/v2',1),
 ('ciliumclusterwidenetworkpolicies','CiliumClusterwideNetworkPolicy',0,'cilium.io/v2',1),
 ('ingressclasses','IngressClass',0,'networking.k8s.io/v1',1),
 ('ingresses','Ingress',1,'networking.k8s.io/v1',1),
 ('runtimeclasses','RuntimeClass',0,'node.k8s.io/v1',1),
 ('persistentvolumes','PersistentVolume',0,'v1',1),
 ('persistentvolumeclaims','PersistentVolumeClaim',1,'v1',1),
 ('storageclasses','StorageClass',0,'storage.k8s.io/v1',1),
 ('csinodes','CSINode',0,'storage.k8s.io/v1',1),
 ('csidrivers','CSIDriver',0,'storage.k8s.io/v1',1),
 ('csistoragecapacities','CSIStorageCapacity',1,'storage.k8s.io/v1',1),
 ('volumeattachments','VolumeAttachment',0,'storage.k8s.io/v1',1),
 ('customresourcedefinitions','CustomResourceDefinition',0,'apiextensions.k8s.io/v1',1),
 ('namespaces','Namespace',0,'v1',1),
 ('nodes','Node',0,'v1',0),
 ('priorityclasses','PriorityClass',0,'scheduling.k8s.io/v1',1),
 ('flowschemas','FlowSchema',0,'flowcontrol.apiserver.k8s.io/v1',1),
 ('prioritylevelconfigurations','PriorityLevelConfiguration',0,'flowcontrol.apiserver.k8s.io/v1',1),
 ('poddisruptionbudgets','PodDisruptionBudget',1,'policy/v1',1),
 ('configmaps','ConfigMap',1,'v1',1),
 ('secrets','Secret',1,'v1',1),
 ('pods','Pod',1,'v1',1),
 ('podtemplates','PodTemplate',1,'v1',1),
 ('services','Service',1,'v1',1),
 ('endpoints','Endpoints',1,'v1',1),
 ('endpointslices','EndpointSlice',1,'discovery.k8s.io/v1',1),
 ('mutatingwebhookconfigurations','MutatingWebhookConfiguration',0,'admissionregistration.k8s.io/v1',1),
 ('validatingwebhookconfigurations','ValidatingWebhookConfiguration',0,'admissionregistration.k8s.io/v1',1),
 ('serviceaccounts','ServiceAccount',1,'v1',1),
 ('events','Event',1,'v1',1),
 ('replicationcontrollers','ReplicationController',1,'v1',1),
 ('jobs','Job',1,'batch/v1',1),
 ('roles','Role',1,'rbac.authorization.k8s.io/v1',1),
 ('rolebindings','RoleBinding',1,'rbac.authorization.k8s.io/v1',1),
 ('clusterroles','ClusterRole',0,'rbac.authorization.k8s.io/v1',1),
 ('clusterrolebindings','ClusterRoleBinding',0,'rbac.authorization.k8s.io/v1',1),
 ('leases','Lease',1,'coordination.k8s.io/v1',1),
 ('controllerrevisions','ControllerRevision',1,'apps/v1',1),
 ('daemonsets','DaemonSet',1,'apps/v1',1),
 ('statefulsets','StatefulSet',1,'apps/v1',1),
 ('replicasets','ReplicaSet',1,'apps/v1',1),
 ('deployments','Deployment',1,'apps/v1',1);
CREATE TEMP TABLE watchable(resource TEXT PRIMARY KEY);
INSERT INTO watchable VALUES
 ('networkpolicies'),('ciliumnetworkpolicies'),('ciliumclusterwidenetworkpolicies'),
 ('controllerrevisions'),('daemonsets'),('replicationcontrollers'),('flowschemas'),('prioritylevelconfigurations'),
 ('runtimeclasses'),('ingressclasses'),('ingresses'),('certificatesigningrequests'),
 ('persistentvolumes'),('persistentvolumeclaims'),('storageclasses'),('csinodes'),('csidrivers'),('csistoragecapacities'),('volumeattachments'),
 ('nodes'),('roles'),('rolebindings'),('customresourcedefinitions'), ('pods'),('secrets'),('configmaps'),('serviceaccounts'),('leases'),
 ('priorityclasses'),('endpoints'),('poddisruptionbudgets'),
 ('jobs'),('statefulsets'),('deployments'),('replicasets'),('services'),('endpointslices'),('mutatingwebhookconfigurations'),('validatingwebhookconfigurations');

CREATE TEMP TRIGGER defaults AFTER INSERT ON objects WHEN new.resource='namespaces' BEGIN
 INSERT INTO objects VALUES('serviceaccounts',new.name,'default',
   json_object('kind','ServiceAccount','apiVersion','v1','metadata',
     json_object('name','default','namespace',new.name,'uid',uuid_v4(),
       'resourceVersion',new.doc->>'$.metadata.resourceVersion')));
END;
CREATE TEMP TRIGGER cascade_ns AFTER DELETE ON objects WHEN old.resource='namespaces' BEGIN
 DELETE FROM objects WHERE ns=old.name;
END;
INSERT INTO objects SELECT 'namespaces','',value,json_object(
 'kind','Namespace','apiVersion','v1','metadata',json_object('name',value,
 'uid',uuid_v4(),'resourceVersion','1','labels',
 json_object('kubernetes.io/metadata.name',value)),'status',json('{"phase":"Active"}'))
 FROM json_each('["default","kube-system","kube-public","kube-node-lease"]'),bootstrap WHERE fresh;
INSERT OR IGNORE INTO objects VALUES
 ('services','default','kubernetes','{"kind":"Service","apiVersion":"v1","metadata":{"name":"kubernetes","namespace":"default","resourceVersion":"1"},"spec":{"clusterIP":"127.0.0.1","ipFamilies":["IPv4"]}}');

CREATE TEMP TABLE endpoints(path PRIMARY KEY, response);
INSERT OR IGNORE INTO objects SELECT 'priorityclasses','',key,json_object('kind','PriorityClass',
 'apiVersion','scheduling.k8s.io/v1','metadata',json_object('name',key,'uid',uuid_v4(),'resourceVersion','1'),
 'value',value,'preemptionPolicy','PreemptLowerPriority')
 FROM json_each('{"system-cluster-critical":2000000000,"system-node-critical":2000001000}');
INSERT INTO endpoints VALUES
 ('/readyz','ok'),('/livez','ok'),('/healthz','ok'),
 ('/version','{"major":"1","minor":"34","gitVersion":"v1.34.1-ir","platform":"linux/@ARCH@"}'),
 ('/api','{"kind":"APIVersions","apiVersion":"v1","versions":["v1"]}');
-- Admission and defaulting build one candidate. The final store write
-- emits one mutation for watches and avoids preparing the full trigger
-- graph separately for each kind-specific default.
CREATE TEMP TABLE candidate_objects(resource,ns,name,doc);
CREATE TEMP TABLE operation(method,resource,ns,name,kind,version,payload,prior,code,query);

CREATE TEMP TABLE trust(cert TEXT NOT NULL);
CREATE TEMP VIEW roots AS
 SELECT name AS namespace,json_object('kind','ConfigMap','apiVersion','v1',
 'metadata',json_object('name','kube-root-ca.crt','namespace',name,
 'uid',uuid_v4(),'resourceVersion',cast(rv AS TEXT)),
 'data',json_object('ca.crt',cert)) AS doc
 FROM objects,trust,revision WHERE resource='namespaces';
CREATE TEMP TRIGGER provision AFTER INSERT ON trust BEGIN
 INSERT INTO objects SELECT 'configmaps',namespace,'kube-root-ca.crt',doc FROM roots WHERE true
 ON CONFLICT(resource,ns,name) DO UPDATE SET doc=json_set(objects.doc,'$.data',json(excluded.doc->'$.data'));
END;
CREATE TEMP TRIGGER publish AFTER INSERT ON objects WHEN new.resource='namespaces' BEGIN
 INSERT INTO objects SELECT 'configmaps',namespace,'kube-root-ca.crt',doc FROM roots WHERE namespace=new.name;
END;
CREATE TEMP TRIGGER restore AFTER DELETE ON objects
 WHEN old.resource='configmaps' AND old.name='kube-root-ca.crt' BEGIN
 INSERT INTO objects SELECT 'configmaps',namespace,'kube-root-ca.crt',doc FROM roots WHERE namespace=old.ns;
END;
CREATE TEMP TRIGGER reconcile AFTER UPDATE OF doc ON objects
 WHEN new.resource='configmaps' AND new.name='kube-root-ca.crt' AND EXISTS(SELECT 1 FROM trust) BEGIN
 UPDATE objects SET doc=json_set(doc,'$.data',json_object('ca.crt',(SELECT cert FROM trust)))
 WHERE resource=new.resource AND ns=new.ns AND name=new.name;
END;

-- Parse comma-separated equality and existence selectors once per request.
-- Preserve the comma-delimited choices inside a set-membership expression.
CREATE TEMP VIEW options AS
WITH pairs AS (
 SELECT substr(value,1,instr(value,'=')-1) AS key,
        substr(value,instr(value,'=')+1) AS val
 FROM route,json_each('['||replace(json_quote(query),'&','","')||']')
), decoded AS (
 SELECT max(val) FILTER(WHERE key='watch') AS watching,
 max(val) FILTER(WHERE key='sendInitialEvents') AS initial,
 max(val) FILTER(WHERE key='allowWatchBookmarks') AS bookmarks,
 cast(max(val) FILTER(WHERE key='resourceVersion') AS INTEGER) AS since,
 replace(replace(replace(replace(replace(replace(replace(replace(
 max(val) FILTER(WHERE key='labelSelector'),'%3D','='),'%28','('),'%29',')'),
 '%2C',','),'%2F','/'),'+',' '),'%20',' '),'==','=') AS label,
 replace(replace(max(val) FILTER(WHERE key='fieldSelector'),'%3D','='),'%2F','/') AS field FROM pairs
)
SELECT watching IS 'true' AS stream,initial IS 'true' AS send_initial,bookmarks IS 'true' AS allow_bookmarks,since,nullif(label,'') AS key,
 (SELECT json_group_array(json_object(
    'name',CASE WHEN instr(value,' in (') THEN substr(value,1,instr(value,' in (')-1)
                WHEN instr(value,'=') THEN substr(value,1,instr(value,'=')-1) ELSE value END,
    'choices',CASE WHEN instr(value,' in (') THEN rtrim(substr(value,instr(value,'(')+1),')')
                   WHEN instr(value,'=') THEN substr(value,instr(value,'=')+1) END))
  FROM json_each(iif(instr(label,' in ('),json_array(label),
   '['||replace(json_quote(label),',','","')||']'))) AS requirements,
 CASE WHEN field LIKE 'metadata.name=%' THEN substr(field,15) END AS wanted,
 CASE WHEN field LIKE 'source=%' OR field LIKE 'reportingController=%'
   THEN substr(field,instr(field,'=')+1) END AS reporter,
 CASE WHEN field LIKE 'spec.signerName=%' THEN substr(field,instr(field,'=')+1) END AS signer
 FROM decoded;

CREATE TEMP VIEW selected AS
 SELECT o.* FROM objects o JOIN operation a USING(resource) CROSS JOIN options f
 WHERE (a.ns='' OR o.ns=a.ns) AND (wanted IS NULL OR o.name=wanted)
 AND (a.resource<>'certificatesigningrequests' OR f.signer IS NULL OR o.doc->>'$.spec.signerName'=f.signer)
 AND (a.resource<>'events' OR f.reporter IS NULL OR
   coalesce(o.doc->>'$.reportingController',o.doc->>'$.reportingComponent',o.doc->>'$.source.component',
            o.doc->>'$.deprecatedSource.component')=f.reporter)
 AND (f.key IS NULL OR NOT EXISTS(SELECT 1 FROM json_each(f.requirements) term WHERE NOT EXISTS(
   SELECT 1 FROM json_each(o.doc,'$.metadata.labels') l
   WHERE l.key=term.value->>'$.name' AND (term.value->>'$.choices' IS NULL
     OR instr(','||(term.value->>'$.choices')||',',','||l.value||',')))));

CREATE TEMP VIEW requested_log AS
 SELECT l.fd,t.cid,t.running,t.exit_code FROM route r JOIN objects o ON o.resource='pods' AND o.ns=r.ns AND o.name=r.item
 JOIN tasks t ON t.uid=o.doc->>'$.metadata.uid' JOIN pod_logs l ON l.uid=t.cid
 WHERE r.sub IN('log','exec') AND (instr('&'||r.query||'&','&container='||t.container_name||'&')
 OR (t.idx=0 AND instr('&'||coalesce(r.query,''),'&container=')=0 AND json_array_length(o.doc,'$.spec.containers')=1));

-- Both Event endpoints address one object. Keep nested JSON, timestamps
-- and series intact when translating between the public field names.
CREATE TEMP VIEW event_documents AS
 WITH names(core,events) AS (VALUES ('message','note'),('involvedObject','regarding'),
   ('source','deprecatedSource'),('firstTimestamp','deprecatedFirstTimestamp'),
   ('lastTimestamp','deprecatedLastTimestamp'),('count','deprecatedCount'),
   ('reportingComponent','reportingController'))
 SELECT o.ns,o.name,json_group_object(
   coalesce(iif(a.version='v1',n.core,n.events),f.key),
   json(CASE WHEN f.key='apiVersion' THEN json_quote(a.version)
    WHEN f.type IN ('array','object') THEN f.value
    WHEN f.type IN ('true','false') THEN f.type ELSE json_quote(f.value) END)) AS converted
 FROM objects o JOIN operation a USING(resource),json_each(o.doc) f
 LEFT JOIN names n ON f.key=iif(a.version='v1',n.events,n.core)
 WHERE o.resource='events' AND o.doc->>'$.apiVersion'<>a.version
 GROUP BY o.ns,o.name;
