UPDATE objects SET doc=json_set(doc,
 '$.status.capacity',json_object('cpu',cast(?1 AS TEXT),'memory',cast(?2 AS TEXT)),
 '$.status.allocatable',json_object('cpu',cast(?1 AS TEXT),'memory',cast(?2 AS TEXT)))
WHERE resource='nodes' AND name='local' AND
 (doc->>'$.status.capacity.cpu' IS NOT cast(?1 AS TEXT) OR doc->>'$.status.capacity.memory' IS NOT cast(?2 AS TEXT));
