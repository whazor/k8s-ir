SELECT code,CASE WHEN code=200 AND (SELECT print_pods FROM route)
 THEN pod_table(body) ELSE body END FROM output;
