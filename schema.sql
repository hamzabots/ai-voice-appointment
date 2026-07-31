-- ============================================================
-- REAL ESTATE VOICE AI BOOKING AGENT — Supabase schema
-- Run top-to-bottom in: Supabase Dashboard > SQL Editor > New Query
-- Safe to re-run (drops and recreates).
-- ============================================================

DROP FUNCTION IF EXISTS public.book_slot(TEXT, DATE, TIME, TEXT, TEXT, TEXT, TEXT, TEXT);
DROP TABLE IF EXISTS call_logs CASCADE;
DROP TABLE IF EXISTS bookings CASCADE;
DROP TABLE IF EXISTS time_slots CASCADE;
DROP TABLE IF EXISTS properties CASCADE;

-- ------------------------------------------------------------
-- 1. PROPERTIES
-- ------------------------------------------------------------
CREATE TABLE properties (
    id            TEXT PRIMARY KEY,               -- 'prop_001'
    name          TEXT NOT NULL,
    address       TEXT NOT NULL,
    city          TEXT NOT NULL DEFAULT 'Bengaluru',
    property_type TEXT NOT NULL,                  -- apartment | villa | plot | commercial
    bedrooms      INTEGER,
    price_range   TEXT,
    description   TEXT,
    agent_name    TEXT NOT NULL,
    agent_email   TEXT NOT NULL,
    is_active     BOOLEAN NOT NULL DEFAULT true,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ------------------------------------------------------------
-- 2. TIME_SLOTS
-- Local wall-clock time for the property's city (IST). Deliberately
-- NOT timestamptz: the office publishes "10:00 on the 5th", and we
-- never want a UTC conversion to shift a viewing across midnight.
-- ------------------------------------------------------------
CREATE TABLE time_slots (
    id               UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    property_id      TEXT NOT NULL REFERENCES properties(id) ON DELETE CASCADE,
    slot_date        DATE NOT NULL,
    slot_time        TIME NOT NULL,
    duration_minutes INTEGER NOT NULL DEFAULT 30,
    is_booked        BOOLEAN NOT NULL DEFAULT false,
    created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (property_id, slot_date, slot_time)
);

-- ------------------------------------------------------------
-- 3. BOOKINGS
-- ------------------------------------------------------------
CREATE TABLE bookings (
    id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    property_id   TEXT NOT NULL REFERENCES properties(id),
    slot_id       UUID NOT NULL REFERENCES time_slots(id),
    caller_name   TEXT NOT NULL,
    caller_phone  TEXT,
    caller_email  TEXT,
    notes         TEXT,
    status        TEXT NOT NULL DEFAULT 'confirmed'
                  CHECK (status IN ('confirmed','cancelled','completed')),
    vapi_call_id  TEXT,
    created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Database-level guarantee: one live booking per slot, ever.
-- Partial index so a cancelled booking frees the slot for rebooking.
CREATE UNIQUE INDEX uniq_confirmed_booking_per_slot
    ON bookings (slot_id) WHERE status = 'confirmed';

-- ------------------------------------------------------------
-- 4. CALL_LOGS
-- ------------------------------------------------------------
CREATE TABLE call_logs (
    id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    vapi_call_id   TEXT,
    caller_phone   TEXT,
    tool_called    TEXT,
    tool_arguments JSONB,
    tool_response  JSONB,
    outcome        TEXT,   -- success | no_slots | slot_taken | property_not_found
                           -- | slot_not_found | date_in_past | bad_arguments
                           -- | unknown_tool | error
    error_message  TEXT,
    latency_ms     INTEGER,
    created_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ------------------------------------------------------------
-- INDEXES
-- ------------------------------------------------------------
CREATE INDEX idx_time_slots_lookup ON time_slots (property_id, slot_date, is_booked);
CREATE INDEX idx_bookings_property ON bookings (property_id);
CREATE INDEX idx_call_logs_call_id ON call_logs (vapi_call_id);
CREATE INDEX idx_call_logs_outcome ON call_logs (outcome, created_at DESC);

-- ============================================================
-- book_slot() — the whole booking as ONE atomic transaction.
--
-- Why an RPC instead of REST GET-then-INSERT-then-PATCH:
--   1. Race safety. "SELECT free? then UPDATE" is a TOCTOU race —
--      two callers can pass the check before either writes. The
--      UPDATE ... WHERE is_booked = false below takes a row lock;
--      exactly one of two concurrent callers gets FOUND = true.
--   2. Rollback. If the INSERT fails, the slot claim rolls back
--      with it. The 3-call REST version leaves an orphaned
--      is_booked = true and permanently burns the slot.
--   3. Latency. 1 HTTP round trip instead of 4. Vapi will give up
--      on a slow tool and the agent apologises to a live caller.
--
-- Addressed by (property_id, date, time) rather than slot UUID —
-- see docs/vapi-setup.md for why UUIDs and LLMs don't mix.
-- ============================================================
CREATE OR REPLACE FUNCTION public.book_slot(
    p_property_id  TEXT,
    p_slot_date    DATE,
    p_slot_time    TIME,
    p_caller_name  TEXT,
    p_caller_phone TEXT DEFAULT NULL,
    p_caller_email TEXT DEFAULT NULL,
    p_vapi_call_id TEXT DEFAULT NULL,
    p_notes        TEXT DEFAULT NULL
)
RETURNS JSONB
LANGUAGE plpgsql
AS $$
DECLARE
    v_prop    properties%ROWTYPE;
    v_slot    time_slots%ROWTYPE;
    v_booking bookings%ROWTYPE;
    v_exists  UUID;
BEGIN
    -- Property must exist and be listed.
    SELECT * INTO v_prop FROM properties
     WHERE id = p_property_id AND is_active = true;
    IF NOT FOUND THEN
        RETURN jsonb_build_object('ok', false, 'outcome', 'property_not_found');
    END IF;

    IF p_slot_date < CURRENT_DATE THEN
        RETURN jsonb_build_object('ok', false, 'outcome', 'date_in_past');
    END IF;

    -- Idempotency: Vapi retries tool calls on timeout. If THIS call
    -- already booked THIS slot, return the existing booking as success
    -- instead of telling the caller their own slot is taken.
    SELECT b.id INTO v_exists
      FROM bookings b
      JOIN time_slots s ON s.id = b.slot_id
     WHERE b.vapi_call_id = p_vapi_call_id
       AND b.status = 'confirmed'
       AND s.property_id = p_property_id
       AND s.slot_date   = p_slot_date
       AND s.slot_time   = p_slot_time;

    IF v_exists IS NOT NULL THEN
        RETURN jsonb_build_object(
            'ok', true, 'outcome', 'success', 'idempotent_replay', true,
            'booking_id', v_exists,
            'property_name', v_prop.name, 'address', v_prop.address,
            'agent_name', v_prop.agent_name, 'agent_email', v_prop.agent_email,
            'slot_date', p_slot_date, 'slot_time', to_char(p_slot_time, 'HH24:MI')
        );
    END IF;

    -- Atomic claim. Row lock; loser of a race gets zero rows.
    UPDATE time_slots
       SET is_booked = true
     WHERE property_id = p_property_id
       AND slot_date   = p_slot_date
       AND slot_time   = p_slot_time
       AND is_booked   = false
    RETURNING * INTO v_slot;

    IF NOT FOUND THEN
        PERFORM 1 FROM time_slots
         WHERE property_id = p_property_id
           AND slot_date   = p_slot_date
           AND slot_time   = p_slot_time;
        IF FOUND THEN
            RETURN jsonb_build_object('ok', false, 'outcome', 'slot_taken');
        END IF;
        RETURN jsonb_build_object('ok', false, 'outcome', 'slot_not_found');
    END IF;

    INSERT INTO bookings (property_id, slot_id, caller_name, caller_phone,
                          caller_email, notes, vapi_call_id)
    VALUES (p_property_id, v_slot.id, p_caller_name,
            NULLIF(p_caller_phone, ''), NULLIF(p_caller_email, ''),
            NULLIF(p_notes, ''), p_vapi_call_id)
    RETURNING * INTO v_booking;

    RETURN jsonb_build_object(
        'ok', true, 'outcome', 'success',
        'booking_id',    v_booking.id,
        'property_name', v_prop.name,
        'address',       v_prop.address,
        'agent_name',    v_prop.agent_name,
        'agent_email',   v_prop.agent_email,
        'caller_name',   v_booking.caller_name,
        'caller_email',  v_booking.caller_email,
        'slot_date',     v_slot.slot_date,
        'slot_time',     to_char(v_slot.slot_time, 'HH24:MI'),
        'duration_minutes', v_slot.duration_minutes
    );
END;
$$;

-- ============================================================
-- RLS
-- No end-user auth in this system; every request arrives from n8n
-- holding the service_role key, which bypasses RLS anyway. Leaving
-- RLS ON with zero policies is the safer default: if the anon key
-- ever leaks, reads still fail closed.
-- ============================================================
ALTER TABLE properties ENABLE ROW LEVEL SECURITY;
ALTER TABLE time_slots ENABLE ROW LEVEL SECURITY;
ALTER TABLE bookings   ENABLE ROW LEVEL SECURITY;
ALTER TABLE call_logs  ENABLE ROW LEVEL SECURITY;

-- ============================================================
-- SEED DATA
-- ============================================================
INSERT INTO properties
    (id, name, address, city, property_type, bedrooms, price_range,
     description, agent_name, agent_email)
VALUES
('prop_001', '3BHK Whitefield Apartment', '42 Palm Meadows, Whitefield',
 'Bengaluru', 'apartment', 3, '1.2 to 1.5 crore',
 'Spacious three bedroom apartment with a balcony overlooking the park. Gated community with a pool and gym.',
 'Rohan Mehta', 'rohan@example.com'),
('prop_002', '2BHK Indiranagar Flat', '15 CMH Road, Indiranagar',
 'Bengaluru', 'apartment', 2, '85 lakh to 95 lakh',
 'Modern two bedroom flat in the heart of Indiranagar. Walking distance to the metro and the 12th Main restaurants.',
 'Priya Sharma', 'priya@example.com'),
('prop_003', 'Villa in Sarjapur', '88 Green Glen Layout, Sarjapur Road',
 'Bengaluru', 'villa', 4, '2.5 crore to 3 crore',
 'Independent four bedroom villa with a private garden and parking for two cars. Quiet neighbourhood near international schools.',
 'Rohan Mehta', 'rohan@example.com');

-- NOTE: price_range and description are written the way a TTS engine
-- should say them. "₹1.2Cr" gets read aloud as "rupee one point two
-- see arr". Never put glyphs or abbreviations in a field that reaches
-- the voice agent.

-- 3 properties x 7 days x 3 slots = 63 rows
INSERT INTO time_slots (property_id, slot_date, slot_time)
SELECT p.id, d::date, t
FROM properties p,
     generate_series(CURRENT_DATE, CURRENT_DATE + INTERVAL '6 days', INTERVAL '1 day') AS d,
     (VALUES ('10:00'::time), ('14:00'::time), ('16:30'::time)) AS times(t)
WHERE p.is_active = true
ON CONFLICT (property_id, slot_date, slot_time) DO NOTHING;

-- ============================================================
-- RE-SEED before a demo (slots decay as CURRENT_DATE moves)
-- ============================================================
-- DELETE FROM time_slots WHERE slot_date < CURRENT_DATE AND is_booked = false;
-- INSERT INTO time_slots (property_id, slot_date, slot_time)
-- SELECT p.id, d::date, t
-- FROM properties p,
--      generate_series(CURRENT_DATE, CURRENT_DATE + INTERVAL '6 days', INTERVAL '1 day') AS d,
--      (VALUES ('10:00'::time), ('14:00'::time), ('16:30'::time)) AS times(t)
-- WHERE p.is_active = true
-- ON CONFLICT (property_id, slot_date, slot_time) DO NOTHING;
