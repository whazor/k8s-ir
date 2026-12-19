-- A prebuilt bundle has no per-container OCI overrides or retry state.
UPDATE tasks SET pid=launch(ref,cid,slot,NULL,NULL,NULL,NULL,NULL)
 WHERE uid=?1 AND ?2=0;
