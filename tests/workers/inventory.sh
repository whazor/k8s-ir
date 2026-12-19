export PGDATA=/data/pg PGHOST=/tmp
pg_ctl -w start -o "-c listen_addresses='' -k /tmp -c dynamic_shared_memory_type=mmap"
psql -X -v ON_ERROR_STOP=1 -d postgres <<'SQL'
CREATE TABLE policy (id int PRIMARY KEY, max_order int NOT NULL);
INSERT INTO policy VALUES (1, 0);
CREATE TABLE stock (
    id int PRIMARY KEY,
    available int NOT NULL CHECK (available >= 0),
    description text NOT NULL
);
-- Keep the rows inline so a small UPDATE touches a large shared relation.
ALTER TABLE stock ALTER COLUMN description SET STORAGE PLAIN;
INSERT INTO stock SELECT id, 12, repeat(md5(id::text), 55)
FROM generate_series(1, 8192) id;
CREATE FUNCTION reserve(sku int, qty int) RETURNS int LANGUAGE sql AS '
    UPDATE stock SET available = available - qty
    WHERE id = sku AND qty BETWEEN 1 AND (SELECT max_order FROM policy WHERE id = 1)
      AND available >= qty
    RETURNING available;
';
VACUUM FREEZE stock;
SELECT pg_relation_size('stock');
SQL
pg_ctl -w stop
