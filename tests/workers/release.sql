SELECT reserve(1, LEAST(10, :cap)) AS balance \gset
UPDATE stock SET available = available + LEAST(10, :cap) WHERE id = 1;
SELECT :balance = 12 - LEAST(10, :cap) AND available = 12 FROM stock WHERE id = 1;
