-- One unit is within every policy. Only the empty shelf can reject it.
UPDATE stock SET available = 0 WHERE id = 1;
SELECT reserve(1, 1) IS NULL AS rejected \gset
SELECT :'rejected'::boolean AND available = 0 FROM stock WHERE id = 1;
