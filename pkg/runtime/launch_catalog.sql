INSERT INTO launch_group SELECT ns,doc,?2 FROM objects
 WHERE resource='pods' AND doc->>'$.metadata.uid'=?1;
