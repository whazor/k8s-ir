DELETE FROM stock WHERE id <= :cap;
SELECT count(*) = 8192 - :cap AND min(id) = :cap + 1 FROM stock;
