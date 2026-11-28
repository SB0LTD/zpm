-- Shared schema of the introspection contract: run before every script.
CREATE SCHEMA app;
CREATE TABLE parent (id integer PRIMARY KEY, code varchar(10) UNIQUE, name text NOT NULL DEFAULT 'x', amount numeric(10,2) DEFAULT 0, created timestamp DEFAULT now(), CONSTRAINT amount_pos CHECK (amount >= 0));
COMMENT ON TABLE parent IS 'parent rows';
COMMENT ON COLUMN parent.name IS 'display name';
CREATE TABLE child (cid serial PRIMARY KEY, pid integer REFERENCES parent(id) ON DELETE CASCADE, code varchar(10), qty int CHECK (qty > 0), note text, FOREIGN KEY (code) REFERENCES parent(code) MATCH FULL ON UPDATE SET NULL DEFERRABLE INITIALLY DEFERRED);
CREATE INDEX child_lower_note ON child (lower(note));
CREATE INDEX child_partial ON child (pid) WHERE qty > 10;
CREATE UNIQUE INDEX child_incl ON child (pid, cid) INCLUDE (note);
CREATE INDEX child_desc ON child (qty DESC NULLS LAST, note);
CREATE TABLE app.item (k bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY, label text, flag boolean DEFAULT true, UNIQUE (label, flag));
CREATE VIEW v1 AS SELECT id, name FROM parent WHERE amount > 1;
CREATE SEQUENCE seq1 START 5 INCREMENT 2;
CREATE FUNCTION add1(a integer, b integer DEFAULT 1) RETURNS integer LANGUAGE sql IMMUTABLE AS 'SELECT a + b';
CREATE FUNCTION trg() RETURNS trigger LANGUAGE plpgsql AS $$BEGIN RETURN NEW; END$$;
CREATE TRIGGER child_trg BEFORE UPDATE ON child FOR EACH ROW WHEN (NEW.qty > 5) EXECUTE FUNCTION trg();
CREATE DOMAIN posint AS integer CHECK (VALUE > 0);
