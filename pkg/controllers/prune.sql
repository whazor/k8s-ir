DELETE FROM objects WHERE ns IN (SELECT ns FROM reconciliation_namespaces) AND resource=?1
 AND doc->>'$.metadata.uid' IN (SELECT child FROM obsolete WHERE ns IN (SELECT ns FROM reconciliation_namespaces));
