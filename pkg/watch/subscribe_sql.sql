INSERT OR REPLACE INTO streams
 SELECT ?1,resource,ns,wanted,key,requirements,nullif(since,0),(SELECT metadata_only FROM route),(SELECT print_pods FROM route) FROM operation,options,revision;
