INSERT INTO owned SELECT ns,uid,?2,uuid_v4(),template FROM parents WHERE uid=?1;
