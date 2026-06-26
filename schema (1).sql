-- ============================================================
-- Roommate Matcher — Core Schema
-- Postgres 15+ with extensions: postgis, vector (pgvector)
-- ============================================================

CREATE EXTENSION IF NOT EXISTS postgis;
CREATE EXTENSION IF NOT EXISTS vector;
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";

-- ------------------------------------------------------------
-- USERS  (auth identity — kept separate from PROFILES so auth
-- can evolve independently, e.g. social login, multiple devices)
-- ------------------------------------------------------------
CREATE TABLE users (
    id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    email           VARCHAR(255) NOT NULL UNIQUE,
    password_hash   VARCHAR(255) NOT NULL,
    phone           VARCHAR(20),
    status          VARCHAR(20) NOT NULL DEFAULT 'ACTIVE',  -- ACTIVE, SUSPENDED, DELETED
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ------------------------------------------------------------
-- PROFILES  (the matching identity — one per user)
-- ------------------------------------------------------------
CREATE TABLE profiles (
    id                  UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    user_id             UUID NOT NULL UNIQUE REFERENCES users(id) ON DELETE CASCADE,

    -- Basic
    display_name        VARCHAR(100) NOT NULL,
    gender               VARCHAR(20),
    gender_preference    VARCHAR(20),     -- ANY, MALE, FEMALE, NON_BINARY
    date_of_birth        DATE,
    bio                  TEXT,             -- free-text, source for embedding

    -- Housing intent
    budget_min            INT,              -- in INR / month
    budget_max             INT,
    move_in_date            DATE,
    lease_duration_months   INT,

    -- Location (PostGIS geography point, SRID 4326 = WGS84 lat/lng)
    location                 GEOGRAPHY(Point, 4326) NOT NULL,
    formatted_address        TEXT,
    locality                 VARCHAR(120),     -- denormalized e.g. "Andheri West"
    place_id                 VARCHAR(255),     -- Google Places place_id

    -- Structured lifestyle attributes (used in weighted scoring)
    -- Each normalized 1-5 unless boolean
    cleanliness_level        SMALLINT CHECK (cleanliness_level BETWEEN 1 AND 5),
    sleep_schedule            VARCHAR(20),      -- EARLY_BIRD, NIGHT_OWL, FLEXIBLE
    smoking                  BOOLEAN DEFAULT false,
    drinking                 VARCHAR(20),      -- NEVER, SOCIALLY, REGULARLY
    pets                     BOOLEAN DEFAULT false,
    pet_friendly              BOOLEAN DEFAULT true,  -- ok living with pets
    social_level              SMALLINT CHECK (social_level BETWEEN 1 AND 5), -- 1=quiet, 5=very social
    noise_tolerance            SMALLINT CHECK (noise_tolerance BETWEEN 1 AND 5),
    guests_frequency           VARCHAR(20),      -- RARELY, SOMETIMES, OFTEN
    food_preference             VARCHAR(20),      -- VEG, NON_VEG, VEGAN, ANY
    work_schedule               VARCHAR(20),      -- WFH, OFFICE, HYBRID, STUDENT

    -- Semantic
    embedding                  VECTOR(1536),    -- OpenAI text-embedding-3-small
    embedding_updated_at        TIMESTAMPTZ,

    -- Status
    profile_status               VARCHAR(20) NOT NULL DEFAULT 'ACTIVE', -- ACTIVE, PAUSED, DELETED
    is_visible                   BOOLEAN NOT NULL DEFAULT true,

    created_at                   TIMESTAMPTZ NOT NULL DEFAULT now(),
    updated_at                   TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Geospatial radius queries (ST_DWithin)
CREATE INDEX idx_profiles_location ON profiles USING GIST (location);

-- Vector similarity search — HNSW preferred over IVFFlat for this scale
-- (better recall at low-medium row counts, no training step required)
CREATE INDEX idx_profiles_embedding ON profiles
    USING hnsw (embedding vector_cosine_ops);

-- Common filter columns
CREATE INDEX idx_profiles_budget ON profiles (budget_min, budget_max);
CREATE INDEX idx_profiles_move_in ON profiles (move_in_date);
CREATE INDEX idx_profiles_status ON profiles (profile_status) WHERE profile_status = 'ACTIVE';

-- ------------------------------------------------------------
-- OUTBOX  (transactional outbox — written in same TX as profile
-- writes, tailed by Debezium, never read directly by app code)
-- ------------------------------------------------------------
CREATE TABLE outbox (
    id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    aggregate_type  VARCHAR(50) NOT NULL,      -- 'PROFILE'
    aggregate_id    UUID NOT NULL,             -- profile.id
    event_type      VARCHAR(50) NOT NULL,      -- 'PROFILE_UPDATED', 'PROFILE_CREATED'
    payload         JSONB NOT NULL,
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE INDEX idx_outbox_created_at ON outbox (created_at);
-- Debezium reads via WAL/logical replication, not this index —
-- kept for manual inspection / replay tooling only.

-- ------------------------------------------------------------
-- SWIPES  (every like/pass action — append-only log)
-- ------------------------------------------------------------
CREATE TABLE swipes (
    id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    swiper_id       UUID NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
    swiped_id       UUID NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
    action          VARCHAR(10) NOT NULL CHECK (action IN ('LIKE', 'PASS')),
    created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),

    CONSTRAINT uq_swiper_swiped UNIQUE (swiper_id, swiped_id)
);

CREATE INDEX idx_swipes_swiper ON swipes (swiper_id);
CREATE INDEX idx_swipes_swiped ON swipes (swiped_id);

-- NOTE: Postgres is the durable system of record for swipes.
-- Redis SETs (likes:{profileId}) are a fast-path cache for the
-- reciprocity check on the hot path — rebuilt from this table
-- if Redis is ever flushed.

-- ------------------------------------------------------------
-- MATCHES  (created when a reciprocal LIKE is detected)
-- ------------------------------------------------------------
CREATE TABLE matches (
    id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    user_a_id       UUID NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
    user_b_id       UUID NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
    status          VARCHAR(20) NOT NULL DEFAULT 'ACTIVE', -- ACTIVE, ARCHIVED, UNMATCHED
    matched_at      TIMESTAMPTZ NOT NULL DEFAULT now(),

    -- Snapshot of compatibility score at match time (for analytics /
    -- "why you matched" — avoids recomputing against a profile that
    -- may have since changed)
    compatibility_score     NUMERIC(5,2),
    score_breakdown          JSONB,

    CONSTRAINT uq_match_pair UNIQUE (user_a_id, user_b_id),
    CONSTRAINT chk_ordered_pair CHECK (user_a_id < user_b_id) -- canonical ordering, avoids duplicate (A,B)/(B,A) rows
);

CREATE INDEX idx_matches_user_a ON matches (user_a_id);
CREATE INDEX idx_matches_user_b ON matches (user_b_id);

-- ------------------------------------------------------------
-- MESSAGES  (chat history — persisted async from the WebSocket path)
-- ------------------------------------------------------------
CREATE TABLE messages (
    id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
    match_id        UUID NOT NULL REFERENCES matches(id) ON DELETE CASCADE,
    sender_id       UUID NOT NULL REFERENCES profiles(id),
    content         TEXT NOT NULL,
    sent_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
    read_at         TIMESTAMPTZ
);

CREATE INDEX idx_messages_match_id_sent_at ON messages (match_id, sent_at);

-- ------------------------------------------------------------
-- Helper: radius search query shape (reference, not a view —
-- keep it as a parameterized query in the repository layer)
-- ------------------------------------------------------------
-- SELECT p.*,
--        ST_Distance(p.location, ST_MakePoint(:lng, :lat)::geography) AS distance_meters
-- FROM profiles p
-- WHERE p.profile_status = 'ACTIVE'
--   AND p.is_visible = true
--   AND ST_DWithin(p.location, ST_MakePoint(:lng, :lat)::geography, :radiusMeters)
--   AND p.budget_min <= :myBudgetMax
--   AND p.budget_max >= :myBudgetMin
--   AND p.id NOT IN (SELECT swiped_id FROM swipes WHERE swiper_id = :myProfileId)
-- ORDER BY distance_meters ASC;
