UPDATE probes SET pending=CASE WHEN tcp THEN tcp_probe(id,slot,port,timeout)
 ELSE http_probe(id,address,port,path,timeout,tls) END,due=unixepoch('now','subsec')+period
 WHERE command IS NULL AND NOT pending AND due<=unixepoch('now','subsec')
 AND typeof(port)='integer' AND port BETWEEN 1 AND 65535
 AND path LIKE '/%' AND path NOT GLOB '*[^a-zA-Z0-9/_.?&=%~-]*';
-- Named ports that failed resolution never reach the network callback.
UPDATE probes SET successes=0,failures=failures+1,due=unixepoch('now','subsec')+period
 WHERE NOT live AND command IS NULL AND NOT pending AND due<=unixepoch('now','subsec')
 AND typeof(port)='text';
SELECT stop(pid) FROM hook_requests WHERE due<=unixepoch('now','subsec') AND pid>1;
UPDATE hook_requests SET passed=0 WHERE due<=unixepoch('now','subsec');
SELECT stop(pid) FROM probes WHERE pid>1 AND cutoff<=unixepoch('now','subsec');
UPDATE probes SET pid=NULL,pending=0,successes=0,failures=failures+1
 WHERE pid IS NOT NULL AND (pid<1 OR cutoff<=unixepoch('now','subsec'));
UPDATE probes SET pid=exec_hook(cid,command),pending=1,due=unixepoch('now','subsec')+period,
 cutoff=unixepoch('now','subsec')+timeout WHERE command IS NOT NULL AND NOT pending
 AND due<=unixepoch('now','subsec');
