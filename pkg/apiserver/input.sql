REPLACE INTO route VALUES(1,?1,?2,?3,CASE WHEN json_valid(?4) THEN ?4 END,?5,?6,?7,?8,?9,?10,
 coalesce(instr(?11,'as=PartialObjectMetadata')>0,0),
 ?2 IN ('/api','/apis') AND EXISTS(
 SELECT 1 FROM json_each('['||replace(json_quote(?11),',','","')||']')
 WHERE instr(value,'g=apidiscovery.k8s.io') AND instr(value||';','v=v2;')
  AND instr(value,'as=APIGroupDiscoveryList')));
