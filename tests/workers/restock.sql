UPDATE stock SET available = available + :cap WHERE id = 1;
SELECT available = 12 + :cap FROM stock WHERE id = 1;
