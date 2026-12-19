INSERT INTO deployment_steps SELECT *,0 FROM deployment_plan
 WHERE ns=(SELECT ns FROM operation);
