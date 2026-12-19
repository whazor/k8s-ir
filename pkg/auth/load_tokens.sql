INSERT INTO tokens SELECT key,value FROM json_each(?1)
 WHERE json_type(?1)='object' AND type='text';
