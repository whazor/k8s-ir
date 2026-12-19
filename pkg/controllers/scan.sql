-- Materialize the cursor before writing children into the same tables.
WITH batch AS MATERIALIZED (
 SELECT uid,desired,coalesce((SELECT sum(1 << slot) FROM owned WHERE parent=uid),0) AS occupied
 FROM parents WHERE ns IN (SELECT ns FROM reconciliation_namespaces) AND (resource='deployments')=?1
)
SELECT uid,desired,occupied FROM batch;
