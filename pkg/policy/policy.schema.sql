-- Only changes to an identity, policy, credential or address require a new
-- snapshot. Invalidate before a launcher can reuse a previous Pod's slot.
CREATE TEMP TRIGGER policy_create BEFORE INSERT ON objects
 WHEN new.resource IN ('networkpolicies','ciliumnetworkpolicies','ciliumclusterwidenetworkpolicies','pods','secrets','namespaces','services')
 BEGIN SELECT policy_dirty(new.resource); END;
CREATE TEMP TRIGGER policy_delete BEFORE DELETE ON objects
 WHEN old.resource IN ('networkpolicies','ciliumnetworkpolicies','ciliumclusterwidenetworkpolicies','pods','secrets','namespaces','services')
 BEGIN SELECT policy_dirty(old.resource); END;
CREATE TEMP TRIGGER policy_edit BEFORE UPDATE OF doc ON objects
 WHEN new.resource IN ('networkpolicies','ciliumnetworkpolicies','ciliumclusterwidenetworkpolicies','secrets','services')
 OR (new.resource IN ('pods','namespaces') AND (old.doc->'$.metadata.labels' IS NOT new.doc->'$.metadata.labels'
  OR old.doc->'$.spec.containers' IS NOT new.doc->'$.spec.containers'
  OR old.doc->'$.status.conditions' IS NOT new.doc->'$.status.conditions'))
 BEGIN SELECT policy_dirty(new.resource); END;
CREATE TEMP TRIGGER policy_task BEFORE INSERT ON tasks
 BEGIN SELECT policy_dirty('tasks'); END;
CREATE TEMP TRIGGER policy_exit BEFORE DELETE ON tasks
 BEGIN SELECT policy_dirty('tasks'); END;
CREATE TEMP TRIGGER policy_status BEFORE UPDATE OF slot,pid,exit_code ON tasks
 BEGIN SELECT policy_dirty('tasks'); END;
