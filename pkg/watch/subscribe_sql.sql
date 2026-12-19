INSERT OR REPLACE INTO streams
 SELECT ?1,resource,ns,wanted,key,requirements,iif(send_initial,NULL,nullif(since,0)),metadata_only,print_pods,
   CASE WHEN send_initial AND allow_bookmarks THEN json_object(
     'apiVersion',iif(metadata_only,'meta.k8s.io/v1',version),
     'kind',iif(metadata_only,'PartialObjectMetadata',kind),
     'metadata',json_object('resourceVersion',cast(rv AS TEXT),
       'annotations',json_object('k8s.io/initial-events-end','true'))) END
 FROM operation,options,revision,(SELECT metadata_only,print_pods FROM route);
