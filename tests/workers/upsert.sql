INSERT INTO stock VALUES (1, :cap, 'incoming'), (8193, :cap, 'new')
ON CONFLICT (id) DO UPDATE SET available = stock.available + EXCLUDED.available;
SELECT count(*) = 2 AND sum(available) = 12 + 2 * :cap FROM stock WHERE id IN (1, 8193);
