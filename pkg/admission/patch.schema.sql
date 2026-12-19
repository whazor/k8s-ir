-- Apply an ordered sequence of JSON Patch operations to one document.
-- Invalid paths and unsupported operations fail the entire patch.
CREATE TEMP TABLE patch_input(original,patch);
CREATE TEMP VIEW patched AS
 WITH RECURSIVE steps AS (
  SELECT p.key AS idx,p.value->>'$.op' AS op,p.value->'$.value' AS val,
   '$'||(SELECT group_concat(CASE WHEN token='-' THEN '[#]'
     WHEN token<>'' AND token NOT GLOB '*[^0-9]*' THEN '['||token||']'
     ELSE '.'||json_quote(token) END,'' ORDER BY pos)
     FROM (SELECT key AS pos,replace(replace(value,'~1','/'),'~0','~') AS token
           FROM json_each('['||replace(json_quote(substr(p.value->>'$.path',2)),'/','","')||']'))) AS path
   FROM patch_input,json_each(patch) p
   WHERE p.type='object' AND substr(p.value->>'$.path',1,1)='/'
 ), applied(idx,doc) AS (
  SELECT 0,original FROM patch_input
  UNION ALL
  SELECT a.idx+1,CASE
    WHEN op='add' AND val IS NOT NULL THEN json_set(doc,path,json(val))
    WHEN op='replace' AND val IS NOT NULL AND json_type(doc,path) IS NOT NULL THEN json_replace(doc,path,json(val))
    WHEN op='remove' AND json_type(doc,path) IS NOT NULL THEN json_remove(doc,path)
    WHEN op='test' AND doc->path=val THEN doc
    END
  FROM applied a JOIN steps s ON s.idx=a.idx WHERE doc IS NOT NULL
 )
 SELECT doc FROM applied,patch_input WHERE idx=json_array_length(patch);
