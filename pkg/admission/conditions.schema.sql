-- A deliberately small CEL subset. Do not silently accept expressions the
-- evaluator cannot run. The right operand is a literal string, never SQL.
CREATE TEMP VIEW conditions AS
 WITH configs AS (
 SELECT doc FROM objects WHERE resource IN ('mutatingwebhookconfigurations','validatingwebhookconfigurations')
 UNION ALL SELECT iif(method=256,json_patch(prior,payload),payload) FROM operation
 WHERE version='admissionregistration.k8s.io/v1' AND method IN(2,8,256) AND code<300
 )
 SELECT DISTINCT c.value->>'$.expression' AS source
 FROM configs,json_each(doc,'$.webhooks') h,json_each(h.value,'$.matchConditions') c;
CREATE TEMP VIEW predicates AS
 WITH split AS (
 SELECT source,trim(source) AS expr,
   CASE WHEN instr(source,'==')>0 THEN '==' WHEN instr(source,'!=')>0 THEN '!=' END AS op
 FROM conditions
 ), parts AS (
 SELECT source,op,trim(substr(expr,1,instr(expr,op)-1)) AS lhs,
  trim(substr(expr,instr(expr,op)+2)) AS rhs FROM split
 )
 SELECT source,op,lhs,substr(rhs,2,length(rhs)-2) AS literal
 FROM parts WHERE lhs IN ('object.metadata.name','object.metadata.namespace','request.operation','request.namespace','request.name')
 AND op IS NOT NULL AND length(rhs)>=2 AND substr(rhs,1,1) IN (char(39),char(34))
 AND substr(rhs,-1)=substr(rhs,1,1) AND instr(substr(rhs,2,length(rhs)-2),substr(rhs,1,1))=0
 AND instr(rhs,char(92))=0;
