DELETE FROM owned WHERE ns IN (SELECT ns FROM reconciliation_namespaces)
 AND child IN (SELECT child FROM actual WHERE doc IS NULL);
