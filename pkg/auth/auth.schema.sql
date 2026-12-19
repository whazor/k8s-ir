-- Tokens never enter the durable resource or watch stores.
CREATE TEMP TABLE tokens(token TEXT PRIMARY KEY, principal TEXT NOT NULL,
 CHECK(length(token)>0 AND length(principal)>0));

-- One decision per request. A review is never stored as an API object.
CREATE TEMP TABLE access_result(id INTEGER PRIMARY KEY,code,allowed,principal);
