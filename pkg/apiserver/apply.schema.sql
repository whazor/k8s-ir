-- Keep the last declared spec per manager for the lifetime of this test
-- cluster. Only JSON apply on custom resources uses this ownership subset.
-- Arrays are atomic. No conflicts or FieldsV1 managedFields are generated.
CREATE TEMP TABLE applied_specs(uid,manager,spec,PRIMARY KEY(uid,manager));
CREATE TEMP TRIGGER forget_specs AFTER DELETE ON objects WHEN instr(old.resource,'.') BEGIN
 DELETE FROM applied_specs WHERE uid=old.doc->>'$.metadata.uid';
END;
CREATE TEMP VIEW apply_request AS
 SELECT substr(value,14) AS manager,route.payload->'$.spec' AS spec
 FROM route,json_each('['||replace(json_quote(query),'&','","')||']')
 WHERE media='application/apply-patch+yaml' AND sub IS NULL AND instr(resource,'.')
 AND value GLOB 'fieldManager=?*' AND json_type(payload,'$.spec')='object' LIMIT 1;

-- Turn omitted fields into merge-patch deletions. Only remove a field
-- that still matches its previous value and has no other declaring manager.
CREATE TEMP VIEW apply_changes AS
 WITH RECURSIVE removed AS (
  SELECT field.fullkey AS path,row_number() OVER (ORDER BY field.fullkey) AS idx
  FROM apply_request req JOIN operation op
  JOIN applied_specs prev ON prev.uid=op.prior->>'$.metadata.uid' AND prev.manager=req.manager
  JOIN json_tree(prev.spec) field
  WHERE op.method=256 AND op.code<300 AND field.key IS NOT NULL AND NOT instr(field.fullkey,'[')
    AND json_type(req.spec,field.path)='object' AND json_type(req.spec,field.fullkey) IS NULL
    AND json_extract(op.prior->'$.spec',field.fullkey) IS field.value
    AND NOT EXISTS(SELECT 1 FROM applied_specs other WHERE other.uid=prev.uid AND other.manager<>prev.manager
                   AND json_type(other.spec,field.fullkey) IS NOT NULL)
 ), patches(idx,spec) AS (
  SELECT 0,spec FROM apply_request
  UNION ALL SELECT r.idx,json_set(p.spec,r.path,NULL) FROM patches p JOIN removed r ON r.idx=p.idx+1
 )
 SELECT spec FROM patches WHERE idx=(SELECT count(*) FROM removed) AND idx>0;
