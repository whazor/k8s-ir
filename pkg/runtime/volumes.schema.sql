-- A volume row owns one private source directory. Only containers in its
-- owning Pod may see the projection.
-- The local node is virtual. A DirectoryOrCreate request under /tmp is a
-- key in its namespace, never a path passed to the host filesystem.
CREATE TEMP TABLE node_dirs(ns,path,source,PRIMARY KEY(ns,path));
CREATE TEMP TRIGGER cleanup_node_dirs AFTER DELETE ON objects WHEN old.resource='namespaces' BEGIN
 SELECT drop_volume(source) FROM node_dirs WHERE ns=old.name;
 DELETE FROM node_dirs WHERE ns=old.name;
END;
-- Local scratch storage follows claim identity across Pod replacements.
CREATE TEMP TABLE claim_dirs(uid PRIMARY KEY,source UNIQUE,retired DEFAULT 0);
CREATE TEMP TRIGGER bind_local AFTER INSERT ON objects
 WHEN new.resource='persistentvolumeclaims' AND (new.doc->>'$.spec.storageClassName'='k8s-ir-local'
 OR (new.doc->>'$.spec.storageClassName'='k8s-ir-browser' AND EXISTS(
   SELECT 1 FROM restored_claims WHERE claim=new.ns||'/'||new.name AND class='k8s-ir-browser')))
 AND coalesce(new.doc->>'$.spec.volumeMode','Filesystem')='Filesystem'
 AND coalesce(new.doc->>'$.spec.volumeName','')='' BEGIN
 INSERT INTO claim_dirs(uid,source) SELECT new.doc->>'$.metadata.uid',source
 FROM restored_claims WHERE claim=new.ns||'/'||new.name AND class=new.doc->>'$.spec.storageClassName';
 DELETE FROM restored_claims WHERE claim=new.ns||'/'||new.name AND class=new.doc->>'$.spec.storageClassName';
 INSERT INTO objects SELECT 'persistentvolumes','','pvc-'||uid,
   json_object('apiVersion','v1','kind','PersistentVolume','metadata',
     json_object('name','pvc-'||uid,'uid',uuid_v4(),'resourceVersion',new.doc->>'$.metadata.resourceVersion'),
     'spec',json_object('storageClassName',new.doc->>'$.spec.storageClassName','persistentVolumeReclaimPolicy','Delete',
       'accessModes',new.doc->'$.spec.accessModes','capacity',new.doc->'$.spec.resources.requests',
       'claimRef',json_object('namespace',new.ns,'name',new.name,'uid',uid),
       'csi',json_object('driver','local.k8s-ir','volumeHandle',uid)),
     'status',json_object('phase','Bound'))
 FROM (SELECT new.doc->>'$.metadata.uid' AS uid);
 UPDATE objects SET doc=json_set(doc,'$.spec.volumeName','pvc-'||(new.doc->>'$.metadata.uid'),
   '$.status',json_object('phase','Bound','accessModes',new.doc->'$.spec.accessModes',
     'capacity',new.doc->'$.spec.resources.requests'))
 WHERE resource=new.resource AND ns=new.ns AND name=new.name;
END;
CREATE TEMP VIEW local_claims AS
 SELECT c.ns,c.name,c.doc->>'$.metadata.uid' AS uid FROM objects c JOIN objects p
 ON p.resource='persistentvolumes' AND p.name=c.doc->>'$.spec.volumeName'
 AND p.doc->>'$.spec.claimRef.uid'=c.doc->>'$.metadata.uid'
 WHERE c.resource='persistentvolumeclaims' AND p.doc->>'$.spec.csi.driver'='local.k8s-ir';
CREATE TEMP TRIGGER cleanup_claim AFTER DELETE ON objects WHEN old.resource='persistentvolumeclaims' BEGIN
 DELETE FROM objects WHERE resource='persistentvolumes' AND name='pvc-'||(old.doc->>'$.metadata.uid')
 AND doc->>'$.spec.csi.driver'='local.k8s-ir' AND doc->>'$.spec.claimRef.uid'=old.doc->>'$.metadata.uid';
 UPDATE claim_dirs SET retired=1 WHERE uid=old.doc->>'$.metadata.uid';
 DELETE FROM claim_dirs WHERE uid=old.doc->>'$.metadata.uid'
   AND NOT EXISTS(SELECT 1 FROM empty_dirs d WHERE d.source=claim_dirs.source);
END;
CREATE TEMP TRIGGER drop_claim_dir AFTER DELETE ON claim_dirs BEGIN
 SELECT drop_volume(old.source);
END;
CREATE TEMP TABLE empty_dirs(uid,name,source,shared DEFAULT 0,PRIMARY KEY(uid,name));
-- A deleted claim can still be mounted until its final consumer exits.
CREATE TEMP TRIGGER release_claim AFTER DELETE ON empty_dirs WHEN old.shared BEGIN
 DELETE FROM claim_dirs WHERE source=old.source AND retired
   AND NOT EXISTS(SELECT 1 FROM empty_dirs WHERE source=old.source);
END;
CREATE TEMP TRIGGER cleanup_empty AFTER DELETE ON empty_dirs WHEN NOT old.shared BEGIN
 SELECT drop_volume(old.source);
END;
CREATE TEMP TABLE volumes(uid,ns,idx,container,volume,destination,source,subpath,readonly,PRIMARY KEY(uid,idx));
CREATE TEMP TABLE files(uid,idx,path,data,mode,PRIMARY KEY(uid,idx,path));
CREATE TEMP TRIGGER project_new AFTER INSERT ON files BEGIN
 SELECT project_file(source,new.path,new.data,new.mode) FROM volumes WHERE uid=new.uid AND idx=new.idx;
END;
CREATE TEMP TRIGGER project_change AFTER UPDATE ON files BEGIN
 SELECT project_file(source,new.path,new.data,new.mode) FROM volumes WHERE uid=new.uid AND idx=new.idx;
END;
CREATE TEMP TRIGGER project_delete AFTER DELETE ON files BEGIN
 SELECT project_file(source,old.path,NULL,-1) FROM volumes WHERE uid=old.uid AND idx=old.idx;
END;
CREATE TEMP TRIGGER cleanup_volume AFTER DELETE ON volumes BEGIN
 DELETE FROM files WHERE uid=old.uid AND idx=old.idx;
 SELECT drop_volume(old.source) WHERE old.source IS NOT NULL AND
   (old.idx>=0 OR NOT EXISTS(SELECT 1 FROM volumes WHERE uid=old.uid AND idx<0));
END;

CREATE TEMP VIEW volume_sources AS
 SELECT v.uid,v.ns,v.idx,v.container,s.key AS part,s.value AS src,
   coalesce(v.volume->>'$.projected.defaultMode',v.volume->>'$.configMap.defaultMode',
            v.volume->>'$.secret.defaultMode',v.volume->>'$.downwardAPI.defaultMode',420) AS mode
 FROM volumes v,json_each(coalesce(v.volume->'$.projected.sources',json_array(json(v.volume)))) s
 WHERE v.source IS NOT NULL;

CREATE TEMP VIEW object_volumes AS
 SELECT v.uid,v.ns,v.idx,v.mode,o.resource,o.doc,
   coalesce(v.src->'$.secret.items',v.src->'$.configMap.items') AS items
 FROM volume_sources v JOIN objects o ON o.ns=v.ns AND (
  (o.resource='configmaps' AND o.name=v.src->>'$.configMap.name')
  OR (o.resource='secrets' AND o.name=coalesce(v.src->>'$.secret.secretName',v.src->>'$.secret.name')));

CREATE TEMP VIEW object_files AS
 WITH data AS (
  SELECT v.uid,v.idx,v.mode,v.items,d.key,
   CASE WHEN v.resource='secrets' THEN decode64(d.value) ELSE d.value END AS content
  FROM object_volumes v,json_each(v.doc,'$.data') d
  UNION ALL
  SELECT v.uid,v.idx,v.mode,v.items,d.key,decode64(d.value)
  FROM object_volumes v,json_each(v.doc,'$.binaryData') d
 )
 SELECT d.uid,d.idx,coalesce(i.value->>'$.path',d.key) AS path,d.content AS data,
  coalesce(i.value->>'$.mode',d.mode) AS mode
 FROM data d LEFT JOIN json_each(d.items) i ON i.value->>'$.key'=d.key
 WHERE coalesce(json_array_length(d.items),0)=0 OR i.value IS NOT NULL;

CREATE TEMP VIEW downward_items AS
 SELECT v.uid,v.idx,v.container,v.idx||':'||v.part||':'||i.key AS position,i.value AS item,
  coalesce(i.value->>'$.mode',v.mode) AS mode
 FROM volume_sources v,json_each(v.src,'$.downwardAPI.items') i;

CREATE TEMP VIEW downward_files AS
 SELECT v.uid,v.idx,v.item->>'$.path' AS path,
  CASE v.item->>'$.fieldRef.fieldPath'
   WHEN 'metadata.name' THEN p.name WHEN 'metadata.namespace' THEN p.ns WHEN 'metadata.uid' THEN t.uid
   WHEN 'metadata.labels' THEN (SELECT group_concat(key||'='||json_quote(value),char(10) ORDER BY key) FROM json_each(p.doc,'$.metadata.labels'))
   WHEN 'metadata.annotations' THEN (SELECT group_concat(key||'='||json_quote(value),char(10) ORDER BY key) FROM json_each(p.doc,'$.metadata.annotations'))
   ELSE (SELECT value FROM resource_env r WHERE r.uid=v.uid AND r.position=v.position)
  END AS data,v.mode
 FROM downward_items v JOIN tasks t ON t.cid=v.uid JOIN objects p ON p.resource='pods' AND p.doc->>'$.metadata.uid'=t.uid;

-- Only a materialized file may be bound from a read-only projection.
-- Writable subdirectories are pinned in the private launcher namespace.
CREATE TEMP TABLE submounts(uid,idx,directory,file,PRIMARY KEY(uid,idx));
CREATE TEMP VIEW volume_mounts AS
 SELECT v.uid,v.idx,CASE WHEN d.source IS NOT NULL THEN
    json_object('destination',destination,'type','bind','source',
                CASE WHEN v.subpath='' THEN d.source ELSE substr(d.source,1,length(d.source)-11)||'/scratch/pin-'||s.idx END,
                'options',json_array('bind',iif(v.readonly,'ro','rw'),'nosuid','nodev'))
   WHEN v.source IS NULL THEN
    json_object('destination',destination,'type','tmpfs','source','tmpfs',
                'options',json('["nosuid","nodev","mode=0777","size=64m"]'))
   ELSE json_object('destination',destination,'type','bind','source',iif(v.subpath='',v.source,s.file),
                'options',json('["bind","ro","nosuid","nodev","noexec"]')) END AS mount
 FROM volumes v JOIN tasks t ON t.cid=v.uid
 LEFT JOIN submounts s ON s.uid=v.uid AND s.idx=v.idx
 LEFT JOIN empty_dirs d ON d.uid=t.uid AND d.name=v.volume->>'$.name';

-- Reconcile mounted projections after an API mutation. Stage a complete
-- namespace snapshot before deleting keys so overlapping sources survive.
CREATE TEMP VIEW refresh_volumes AS SELECT ns FROM volumes WHERE false;
CREATE TEMP TABLE desired_files(uid,idx,path,data,mode,PRIMARY KEY(uid,idx,path));
CREATE TEMP TRIGGER refresh_files INSTEAD OF INSERT ON refresh_volumes BEGIN
 INSERT OR REPLACE INTO desired_files
 SELECT f.* FROM (SELECT * FROM object_files UNION ALL SELECT * FROM downward_files) f
 JOIN volumes v USING(uid,idx) WHERE v.ns=new.ns;
 DELETE FROM files WHERE idx>=0 AND uid IN(SELECT uid FROM volumes WHERE ns=new.ns)
   AND NOT EXISTS(SELECT 1 FROM desired_files d
                  WHERE d.uid=files.uid AND d.idx=files.idx AND d.path=files.path);
 INSERT INTO files SELECT * FROM desired_files WHERE true
 ON CONFLICT(uid,idx,path) DO UPDATE SET data=excluded.data,mode=excluded.mode
 WHERE files.data IS NOT excluded.data OR files.mode IS NOT excluded.mode;
 DELETE FROM desired_files;
END;

-- Negative mount indices belong to kubelet-generated files. Explicit
-- volumeMounts at the same path always win.
CREATE TEMP VIEW pod_files AS
 WITH identity AS (
  SELECT uid,ns,slot,doc,substr(coalesce(nullif(doc->>'$.spec.hostname',''),doc->>'$.metadata.name'),1,63) AS host,
   nullif(doc->>'$.spec.subdomain','') AS domain,doc->>'$.spec.dnsPolicy' IS 'None' AS custom
  FROM workload
 )
 SELECT uid,-1 AS idx,'hosts' AS path,
   '127.0.0.1 localhost'||char(10)||'::1 localhost ip6-localhost ip6-loopback'||char(10)||
   printf('fd42::%x ',slot)||iif(domain IS NULL,'',host||'.'||domain||'.'||ns||'.svc.cluster.local ')||host||char(10)||
   '10.42.0.'||slot||' '||iif(domain IS NULL,'',host||'.'||domain||'.'||ns||'.svc.cluster.local ')||host||char(10)||
   coalesce((SELECT group_concat((a.value->>'$.ip')||' '||
     (SELECT group_concat(value,' ') FROM json_each(a.value,'$.hostnames'))||char(10),'')
     FROM json_each(doc,'$.spec.hostAliases') a),'') AS data FROM identity
 UNION ALL SELECT uid,-2,'resolv.conf',
   iif(custom,'','nameserver 10.42.0.1'||char(10))||
   coalesce((SELECT group_concat('nameserver '||value||char(10),'') FROM json_each(doc,'$.spec.dnsConfig.nameservers')),'')||
   'search '||iif(custom,'',ns||'.svc.cluster.local svc.cluster.local cluster.local ')||
   coalesce((SELECT group_concat(value,' ') FROM json_each(doc,'$.spec.dnsConfig.searches')),'')||char(10)||
   'options attempts:1 timeout:2 '||iif(custom,'','ndots:5 ')||
   coalesce((SELECT group_concat((value->>'$.name')||coalesce(':'||(value->>'$.value'),''),' ')
     FROM json_each(doc,'$.spec.dnsConfig.options')),'')||char(10) FROM identity
 UNION ALL SELECT uid,-3,'hostname',host||char(10) FROM identity;
