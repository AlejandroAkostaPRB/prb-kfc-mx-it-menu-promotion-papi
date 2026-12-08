-- Propuesta para staging. Depende de business.rsp_releases y de la migración V031 de generación.
BEGIN;
CREATE SCHEMA menu_promotion;

CREATE TABLE menu_promotion.calendar (
    server_env text PRIMARY KEY CHECK (server_env IN ('DEV', 'UAT', 'PRD')),
    time_zone text NOT NULL,
    opens_at time NOT NULL,
    allowed_days smallint[] NOT NULL DEFAULT ARRAY[1, 2, 3, 4]::smallint[],
    blocked_dates date[] NOT NULL DEFAULT '{}',
    blocked_month_days text[] NOT NULL DEFAULT ARRAY['12-24', '12-31', '05-10']
);

-- Contrato normalizado que debe alimentar el dueño de la certificación y las
-- precondiciones desde sus fuentes autoritativas, en la misma transacción.
CREATE TABLE menu_promotion.eligibility (
    release_id uuid NOT NULL REFERENCES business.rsp_releases,
    server_env text NOT NULL REFERENCES menu_promotion.calendar,
    generation_id text NOT NULL,
    certification_id text NOT NULL,
    robot_passed boolean NOT NULL DEFAULT false,
    certification_current boolean NOT NULL DEFAULT false,
    writes_audited boolean NOT NULL DEFAULT false,
    emergency_clear boolean NOT NULL DEFAULT false,
    PRIMARY KEY (release_id, server_env)
);

CREATE TABLE menu_promotion.work (
    release_id uuid PRIMARY KEY REFERENCES business.rsp_releases,
    server_env text NOT NULL REFERENCES menu_promotion.calendar,
    rsp_ref text NOT NULL CHECK (rsp_ref <> ''),
    release_code text NOT NULL CHECK (char_length(release_code) BETWEEN 1 AND 50),
    generation_id text NOT NULL,
    merge_id bigint NOT NULL CHECK (merge_id BETWEEN 1 AND 999999999999999999),
    source_db_id smallint NOT NULL CHECK (source_db_id > 0 AND source_db_id <> 2),
    certification_id text NOT NULL CHECK (certification_id <> ''),
    correlation_id text NOT NULL CHECK (correlation_id <> ''),
    application_date date NOT NULL,
    scheduled_at timestamptz NOT NULL,
    state text NOT NULL CHECK (state IN ('SCHEDULED', 'WAITING_CALENDAR', 'CANCELLED',
        'DISPATCHING', 'POLLING', 'RECONCILE', 'ON_HOLD', 'MERGE_CONFIRMED')),
    fence bigint NOT NULL DEFAULT 0,
    lease_until timestamptz,
    next_action_at timestamptz NOT NULL,
    dispatch_at timestamptz,
    deadline_at timestamptz,
    dispatch_fence bigint,
    UNIQUE (server_env, merge_id)
);
CREATE INDEX promotion_due ON menu_promotion.work (server_env, next_action_at, release_id)
    WHERE state IN ('SCHEDULED', 'DISPATCHING', 'POLLING', 'RECONCILE');

CREATE TABLE menu_promotion.event (
    event_id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    release_id uuid NOT NULL REFERENCES menu_promotion.work,
    step text NOT NULL,
    state text NOT NULL,
    occurred_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    evidence jsonb NOT NULL DEFAULT '{}'
);

CREATE TABLE menu_promotion.step (
    release_id uuid NOT NULL REFERENCES menu_promotion.work,
    step text NOT NULL CHECK (step IN ('11', '12', '12.1', '13.1a', '13.1b', '13.2', '14')),
    state text NOT NULL CHECK (state IN ('CONFIRMED', 'PENDING_INTEGRATION')),
    evidence jsonb NOT NULL DEFAULT '{}',
    updated_at timestamptz NOT NULL DEFAULT clock_timestamp(),
    PRIMARY KEY (release_id, step)
);

-- El productor solo puede reprogramar antes de la frontera de inicio del paso 11.
CREATE FUNCTION menu_promotion.schedule(
    p_release uuid, p_env text, p_rsp text, p_generation text, p_merge bigint,
    p_origin smallint, p_certification text, p_correlation text, p_application date
) RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    c menu_promotion.calendar%ROWTYPE;
    v_code text;
    v_at timestamptz;
    v_state text;
    v_day date := p_application - 1;
BEGIN
    SELECT * INTO STRICT c FROM menu_promotion.calendar WHERE server_env = p_env;
    SELECT code INTO STRICT v_code FROM business.rsp_releases WHERE release_id = p_release;
    v_at := (v_day + c.opens_at) AT TIME ZONE c.time_zone;
    v_state := CASE WHEN extract(isodow FROM v_day) = ANY(c.allowed_days)
        AND NOT (v_day = ANY(c.blocked_dates) OR to_char(v_day, 'MM-DD') = ANY(c.blocked_month_days))
        THEN 'SCHEDULED' ELSE 'WAITING_CALENDAR' END;
    INSERT INTO menu_promotion.work AS w (release_id, server_env, rsp_ref, release_code, generation_id,
        merge_id, source_db_id, certification_id, correlation_id, application_date, scheduled_at, state, next_action_at)
    VALUES (p_release, p_env, p_rsp, v_code, p_generation, p_merge, p_origin, p_certification,
        p_correlation, p_application, v_at, v_state, v_at)
    ON CONFLICT (release_id) DO UPDATE SET
        server_env = excluded.server_env, rsp_ref = excluded.rsp_ref, release_code = excluded.release_code,
        generation_id = excluded.generation_id, merge_id = excluded.merge_id, source_db_id = excluded.source_db_id,
        certification_id = excluded.certification_id, correlation_id = excluded.correlation_id,
        application_date = excluded.application_date, scheduled_at = excluded.scheduled_at,
        next_action_at = excluded.next_action_at, state = excluded.state, fence = w.fence + 1, lease_until = NULL
    WHERE w.dispatch_at IS NULL;
    IF NOT FOUND THEN RETURN 'ALREADY_STARTED'; END IF;
    INSERT INTO menu_promotion.event (release_id, step, state, evidence)
    VALUES (p_release, '11', v_state, jsonb_build_object('scheduledAt', v_at, 'certificationId', p_certification));
    RETURN v_state;
END $$;

CREATE FUNCTION menu_promotion.cancel(p_release uuid, p_actor text)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    UPDATE menu_promotion.work SET state = 'CANCELLED', fence = fence + 1, lease_until = NULL
    WHERE release_id = p_release AND dispatch_at IS NULL AND state <> 'CANCELLED';
    IF NOT FOUND THEN RETURN false; END IF;
    INSERT INTO menu_promotion.event (release_id, step, state, evidence)
    VALUES (p_release, '11', 'CANCELLED', jsonb_build_object('actor', p_actor));
    RETURN true;
END $$;

-- El token creciente impide que un trabajador vencido grabe sobre un reclamo nuevo.
CREATE FUNCTION menu_promotion.claim(p_env text, p_lease integer)
RETURNS TABLE (release_id uuid, rsp_ref text, release_code text, generation_id text, merge_id bigint,
    source_db_id smallint, certification_id text, correlation_id text, fence bigint, action text)
LANGUAGE sql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
    WITH candidate AS (
        SELECT w.release_id FROM menu_promotion.work w
        WHERE w.server_env = p_env AND p_lease > 0 AND w.next_action_at <= clock_timestamp()
          AND w.state IN ('SCHEDULED', 'DISPATCHING', 'POLLING', 'RECONCILE')
          AND (w.lease_until IS NULL OR w.lease_until <= clock_timestamp())
        ORDER BY w.next_action_at, w.release_id
        LIMIT 1 FOR UPDATE SKIP LOCKED
    )
    UPDATE menu_promotion.work w
    SET fence = w.fence + 1, lease_until = clock_timestamp() + make_interval(secs => p_lease)
    FROM candidate c WHERE w.release_id = c.release_id
    RETURNING w.release_id, w.rsp_ref, w.release_code, w.generation_id, w.merge_id,
        w.source_db_id, w.certification_id, w.correlation_id, w.fence,
        CASE WHEN w.state = 'SCHEDULED' THEN 'BEGIN' ELSE 'POLL' END
$$;

-- Valida con bloqueos y persiste la intención antes de retornar al solicitante HTTP.
CREATE FUNCTION menu_promotion.begin_merge(p_release uuid, p_fence bigint, p_deadline integer)
RETURNS jsonb LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    w menu_promotion.work%ROWTYPE;
    c menu_promotion.calendar%ROWTYPE;
    v_reason text;
    v_state text;
    v_local timestamp;
BEGIN
    SELECT * INTO w FROM menu_promotion.work
    WHERE release_id = p_release AND fence = p_fence AND state = 'SCHEDULED'
      AND lease_until > clock_timestamp() FOR UPDATE;
    IF NOT FOUND THEN RETURN jsonb_build_object('outcome', 'STALE'); END IF;
    IF p_deadline <= 0 OR p_deadline IS NULL THEN RAISE EXCEPTION 'Invalid deadline'; END IF;
    SELECT * INTO STRICT c FROM menu_promotion.calendar WHERE server_env = w.server_env FOR SHARE;
    v_local := clock_timestamp() AT TIME ZONE c.time_zone;
    IF v_local::date <> w.application_date - 1 OR v_local::time < c.opens_at
        OR NOT (extract(isodow FROM v_local) = ANY(c.allowed_days))
        OR v_local::date = ANY(c.blocked_dates)
        OR to_char(v_local, 'MM-DD') = ANY(c.blocked_month_days) THEN
        v_state := 'WAITING_CALENDAR';
        v_reason := 'OUTSIDE_CALENDAR';
    ELSE
        PERFORM 1
        FROM business.rsp_releases r
        JOIN business.rsp_generation_runs g ON g.release_id = r.release_id
        JOIN menu_promotion.eligibility e ON e.release_id = r.release_id AND e.server_env = g.server_env
        WHERE r.release_id = p_release AND r.code = w.release_code AND r.instance = w.source_db_id
          AND NOT r.is_emergency
          AND g.server_env = w.server_env AND g.generation_id = w.generation_id AND g.yrg_gen_id = w.merge_id
          AND g.production_date = w.application_date AND g.instance = w.source_db_id
          AND g.content_revision = r.content_revision AND g.status = 'DONE'
          AND g.business_status = 'COMPLETED' AND g.gate_result = 'CLEAN'
          AND e.generation_id = w.generation_id AND e.certification_id = w.certification_id
          AND e.robot_passed AND e.certification_current AND e.writes_audited AND e.emergency_clear
          AND NOT EXISTS (SELECT 1 FROM business.rsp_generation_runs newer
            WHERE newer.release_id = r.release_id AND newer.server_env = w.server_env AND newer.run_id > g.run_id
              AND newer.status IN ('DONE', 'TRIGGERING', 'RUNNING', 'UNKNOWN', 'TIMED_OUT'))
        FOR SHARE OF r, g, e;
        IF NOT FOUND THEN
            v_state := 'ON_HOLD';
            v_reason := 'PRECONDITIONS_NOT_MET';
        END IF;
    END IF;
    IF v_state IS NOT NULL THEN
        UPDATE menu_promotion.work SET state = v_state, lease_until = NULL WHERE release_id = p_release;
        INSERT INTO menu_promotion.event (release_id, step, state, evidence)
        VALUES (p_release, '11', v_state, jsonb_build_object('reason', v_reason));
        RETURN jsonb_build_object('outcome', v_state, 'reason', v_reason);
    END IF;
    UPDATE menu_promotion.work SET state = 'DISPATCHING', dispatch_at = clock_timestamp(), dispatch_fence = fence,
        deadline_at = clock_timestamp() + make_interval(secs => p_deadline) WHERE release_id = p_release;
    INSERT INTO menu_promotion.event (release_id, step, state, evidence)
    VALUES (p_release, '11', 'DISPATCHING', jsonb_build_object('certificationId', w.certification_id,
        'generationId', w.generation_id, 'mergeId', w.merge_id, 'sourceDbId', w.source_db_id,
        'correlationId', w.correlation_id));
    RETURN jsonb_build_object('outcome', 'AUTHORIZED');
END $$;

CREATE FUNCTION menu_promotion.record_merge(p_release uuid, p_fence bigint, p_merge bigint,
    p_outcome text, p_evidence jsonb, p_poll integer)
RETURNS text LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    w menu_promotion.work%ROWTYPE;
    v_state text;
BEGIN
    SELECT * INTO w FROM menu_promotion.work
    WHERE release_id = p_release AND fence = p_fence AND merge_id = p_merge
      AND state IN ('DISPATCHING', 'POLLING', 'RECONCILE') AND lease_until > clock_timestamp() FOR UPDATE;
    IF NOT FOUND THEN RETURN 'STALE'; END IF;
    IF p_poll IS NULL OR p_poll <= 0 OR p_outcome IS NULL
        OR p_outcome NOT IN ('ACCEPTED', 'DUPLICATE', 'PENDING', 'UNCONFIRMED', 'CONFIRMED', 'HOLD') THEN
        RAISE EXCEPTION 'Invalid observation';
    END IF;
    IF (p_outcome IN ('ACCEPTED', 'DUPLICATE') AND w.dispatch_fence <> p_fence)
        OR (p_outcome IN ('PENDING', 'CONFIRMED') AND w.dispatch_fence = p_fence) THEN
        RAISE EXCEPTION 'Observation does not match claimed action';
    END IF;
    v_state := CASE WHEN p_outcome = 'CONFIRMED' THEN 'MERGE_CONFIRMED'
        WHEN p_outcome = 'HOLD' OR clock_timestamp() >= w.deadline_at THEN 'ON_HOLD'
        WHEN p_outcome IN ('ACCEPTED', 'PENDING') THEN 'POLLING'
        ELSE 'RECONCILE' END;
    UPDATE menu_promotion.work SET state = v_state, lease_until = NULL,
        next_action_at = clock_timestamp() + make_interval(secs => p_poll) WHERE release_id = p_release;
    INSERT INTO menu_promotion.event (release_id, step, state, evidence)
    VALUES (p_release, '11', v_state, coalesce(p_evidence, '{}') || jsonb_build_object('observation', p_outcome));
    IF v_state = 'MERGE_CONFIRMED' THEN
        INSERT INTO menu_promotion.step (release_id, step, state, evidence)
        VALUES (p_release, '11', 'CONFIRMED', p_evidence),
               (p_release, '12', 'PENDING_INTEGRATION', '{}'),
               (p_release, '12.1', 'PENDING_INTEGRATION', '{}'),
               (p_release, '13.1a', 'PENDING_INTEGRATION', '{}'),
               (p_release, '13.1b', 'PENDING_INTEGRATION', '{}'),
               (p_release, '13.2', 'PENDING_INTEGRATION', '{}'),
               (p_release, '14', 'PENDING_INTEGRATION', '{}');
    END IF;
    RETURN v_state;
END $$;

-- Uso del operador después de revisar el caso con PRB. Reactiva solo GET.
CREATE FUNCTION menu_promotion.resume_reconciliation(p_release uuid, p_reference text, p_deadline integer)
RETURNS boolean LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF nullif(btrim(p_reference), '') IS NULL OR p_deadline IS NULL OR p_deadline <= 0 THEN
        RAISE EXCEPTION 'Reconciliation reference and deadline are required';
    END IF;
    UPDATE menu_promotion.work SET state = 'RECONCILE', fence = fence + 1, lease_until = NULL,
        next_action_at = clock_timestamp(), deadline_at = clock_timestamp() + make_interval(secs => p_deadline)
    WHERE release_id = p_release AND state = 'ON_HOLD' AND dispatch_at IS NOT NULL;
    IF NOT FOUND THEN RETURN false; END IF;
    INSERT INTO menu_promotion.event (release_id, step, state, evidence)
    VALUES (p_release, '11', 'RECONCILE', jsonb_build_object('reference', p_reference));
    RETURN true;
END $$;

REVOKE ALL ON SCHEMA menu_promotion FROM PUBLIC;
REVOKE EXECUTE ON ALL FUNCTIONS IN SCHEMA menu_promotion FROM PUBLIC;
COMMIT;
