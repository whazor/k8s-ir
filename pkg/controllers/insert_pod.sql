INSERT INTO objects
 SELECT resource,ns,name,doc FROM pod_documents WHERE parent=?1 AND slot=?2;
