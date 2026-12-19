BEGIN;
UPDATE stock SET available = available - LEAST(:cap, 12) WHERE id = 1;
UPDATE stock SET available = available + LEAST(:cap, 12) WHERE id = 8192;
COMMIT;
SELECT sum(available) = 24 AND max(available) = 12 + LEAST(:cap, 12)
FROM stock WHERE id IN (1, 8192);
