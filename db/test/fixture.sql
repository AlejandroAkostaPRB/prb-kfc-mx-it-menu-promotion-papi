CREATE SCHEMA business;
CREATE TABLE business.rsp_releases (
    release_id uuid PRIMARY KEY, code text NOT NULL, instance smallint NOT NULL,
    content_revision integer NOT NULL, is_emergency boolean NOT NULL
);
CREATE TABLE business.rsp_generation_runs (
    run_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    release_id uuid NOT NULL REFERENCES business.rsp_releases, server_env text NOT NULL,
    generation_id text NOT NULL, yrg_gen_id bigint NOT NULL, instance smallint NOT NULL,
    content_revision integer NOT NULL, status text NOT NULL, business_status text NOT NULL,
    gate_result text NOT NULL, production_date date NOT NULL
);
