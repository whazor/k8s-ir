BEGIN;
UPDATE stock SET available = 0 WHERE id = 1;
ROLLBACK;
SELECT available = 12 FROM stock WHERE id = 1;
