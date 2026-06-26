# Roommate Matcher — System Architecture (v2)

A Bumble-inspired roommate-matching platform: swipe-based discovery, hybrid (structured + semantic) compatibility scoring, geospatial + map-based search, and group/listing matching.

This document supersedes the v1 architecture doc — all diagrams below reflect the current design, including groups, listings, the polymorphic swipe/match model, the notification service, and the combined geo+vibe search endpoint.

---

## 1. Goals

- Demonstrate distributed systems depth beyond the BookMyShow clone: a **recommendation/matching engine**, **geospatial search**, and a **semantic embedding pipeline**.
- Reuse proven architectural patterns (outbox + CDC, Kafka event backbone, Redis for ephemeral state, observability stack) instead of reinventing them — interview narrative: *"I applied the same outbox-driven async pattern across two different domains."*
- Stay demoable at every phase. Ship a working spine first; layer intelligence, groups, and listings on top.

---

## 2. Tech stack

| Layer | Choice | Rationale |
|---|---|---|
| Frontend | Angular | Existing skill — focus effort on backend depth |
| Maps / geo UI | Google Maps Platform (Places Autocomplete, Maps JavaScript API, Distance Matrix API) | Visual demo impact; address capture without separate geocoding step |
| API gateway | Spring Cloud Gateway | Single entry point, JWT validation, routing |
| Services | Spring Boot (Java) | Profile, Group, Listing, Matching, Swipe, Chat, Notification, Embedding Worker |
| Primary DB | PostgreSQL + **PostGIS** + **pgvector** | One database for relational data, geospatial queries, and vector search — avoids a third specialized store |
| Cache / ephemeral state | Redis | Candidate queue cache, reciprocal-like sets, pub/sub for chat fanout |
| Event backbone | Apache Kafka | profile.updated, match.created, message.sent events |
| CDC | Debezium | Captures outbox table changes, guarantees no lost embedding-refresh events |
| Embeddings | Spring AI + OpenAI `text-embedding-3-small` | Clean abstraction over OpenAI client with retry/observability hooks |
| Real-time chat | WebSocket + STOMP | Direct reuse of BookMyShow notification pattern |
| Push/email notifications | Firebase Cloud Messaging + transactional email (SES/SendGrid) | Decoupled Kafka consumer, no new infra pattern |
| Resilience | Resilience4j / Istio retries | Wraps OpenAI calls — circuit breaker so embedding API flakiness doesn't cascade |
| Auth | Spring Security + JWT | Standard, no novelty budget spent here |
| Observability | Micrometer + OTel → Prometheus / Grafana / Loki / Tempo | Same stack as BookMyShow — copy-adapt config |
| Deployment | Docker Compose (local) → Kubernetes manifests (demo) | Matches existing DevOps roadmap (Helm/ArgoCD) |

---

## 3. High-level architecture

```mermaid
flowchart TB
    subgraph Client
        A[Angular client]
    end

    subgraph Edge
        G[API Gateway]
    end

    subgraph Services
        P[Profile Service<br/>CRUD + Outbox]
        GR[Group Service<br/>Create / Invite / Join]
        L[Listing Service<br/>CRUD]
        M[Matching Service<br/>Geo + Vibe search]
        S[Swipe Service<br/>Like / Pass / Match]
        C[Chat Service<br/>WebSocket + STOMP]
        N[Notification Service<br/>Push / Email / In-app]
    end

    subgraph Data
        PG[(PostgreSQL<br/>+ PostGIS + pgvector)]
        RD[(Redis<br/>Candidate cache, Like sets, Pub/Sub)]
    end

    subgraph Async
        DBZ[Debezium CDC]
        KFK[/Kafka Topics/]
        EW[Embedding Worker<br/>Spring AI]
        OAI[(OpenAI<br/>text-embedding-3-small)]
        FCM[(FCM / Email)]
    end

    A -->|REST / WebSocket| G
    G --> P
    G --> GR
    G --> L
    G --> M
    G --> S
    G --> C
    G --> N

    P --> PG
    GR --> PG
    L --> PG
    M --> PG
    M --> RD
    S --> PG
    S --> RD
    S -->|match.created| KFK
    C --> RD
    C -->|message.sent| KFK

    PG -.WAL.-> DBZ
    DBZ -->|profile.updated| KFK
    KFK --> EW
    EW --> OAI
    EW -->|writes vector| PG

    KFK --> N
    N --> FCM
```

---

## 4. Entity model — polymorphic swipe/match targets

The core modeling decision in v2: a swipe or match target is **either a profile or a group** (which may or may not have a listing attached). A solo person is a "group of 1" with no listing yet; "3 of us need a 4th" is a group of 3; a group that already has a place posts a listing and flips status to `HAS_PLACE`. This single abstraction avoids forking into parallel swipe/match systems for people vs. listings.

```mermaid
erDiagram
    PROFILES ||--o{ GROUP_MEMBERS : belongs_to
    GROUPS ||--o{ GROUP_MEMBERS : has
    GROUPS ||--o| LISTINGS : may_post
    PROFILES ||--o{ SWIPES : performs
    SWIPES }o--o| PROFILES : "targets (optional)"
    SWIPES }o--o| GROUPS : "targets (optional)"
    PROFILES ||--o{ MATCHES : "is profile_a in"
    MATCHES }o--o| PROFILES : "target (optional)"
    MATCHES }o--o| GROUPS : "target (optional)"
    MATCHES ||--o{ MESSAGES : contains

    PROFILES {
        uuid id PK
        string display_name
        string bio
        geography location
        vector embedding
        jsonb lifestyle_prefs
    }
    GROUPS {
        uuid id PK
        string status
        uuid created_by FK
    }
    GROUP_MEMBERS {
        uuid group_id FK
        uuid profile_id FK
        string role
    }
    LISTINGS {
        uuid id PK
        uuid group_id FK
        geography location
        int rent_per_person
        int bedrooms_available
    }
    SWIPES {
        uuid id PK
        uuid swiper_profile_id FK
        uuid target_profile_id FK
        uuid target_group_id FK
        string action
    }
    MATCHES {
        uuid id PK
        uuid profile_a_id FK
        uuid target_profile_id FK
        uuid target_group_id FK
        numeric compatibility_score
        string status
    }
    MESSAGES {
        uuid id PK
        uuid match_id FK
        uuid sender_id FK
        string content
    }
```

**Constraint enforced at the DB layer:** on both `SWIPES` and `MATCHES`, exactly one of `target_profile_id` / `target_group_id` is non-null (`CHECK` constraint) — never both, never neither.

---

## 5. Geo + vibe combined search flow

The map view (pins + ranked card list) is driven by **one endpoint, one ranked result array** — never separate calls for "list data" and "map data." This guarantees the match percentage shown on a pin always agrees with the percentage on its card, and that dragging the radius circle re-runs the exact same filter the cards are sorted by.

```mermaid
flowchart TB
    MV["Map view (Angular)<br/>center, radius, filter pill"]
    EP["GET /matching/search<br/>one endpoint, one query"]

    subgraph MS["Matching service"]
        direction LR
        GEO["PostGIS<br/>ST_DWithin"]
        VEC["pgvector<br/>cosine rank"]
    end

    RES["One ranked result array<br/>profile or listing + score + distance"]
    LIST["Ranked card list"]
    PINS["Map pins with % badge"]

    MV --> EP --> MS
    GEO --- VEC
    MS --> RES
    RES --> LIST
    RES --> PINS
    PINS -.drag radius, debounced.-> EP
```

Hard filters run first (geo radius via `ST_DWithin`, budget, gender preference, already-swiped exclusion, and `filter` pill: `top_matches` / `has_apartment` / `looking`), narrowing to ≤100 rows. Semantic re-ranking (pgvector cosine) and structured weighted scoring (see §8) are then applied to produce the final `compatibilityScore` per result — identical for both `PROFILE` and `LISTING` result types.

---

## 6. Async embedding pipeline (outbox + CDC)

```mermaid
sequenceDiagram
    participant Client as Angular Client
    participant Profile as Profile Service
    participant PG as Postgres (profile + outbox)
    participant Debezium
    participant Kafka
    participant Worker as Embedding Worker
    participant OpenAI

    Client->>Profile: PUT /profile (bio, prefs)
    Profile->>PG: BEGIN TX
    Profile->>PG: UPDATE profiles SET ...
    Profile->>PG: INSERT INTO outbox (event=profile.updated)
    Profile->>PG: COMMIT
    Profile-->>Client: 200 OK (fast, no embedding wait)

    Debezium->>PG: Tail WAL
    Debezium->>Kafka: Publish profile.updated event

    Kafka->>Worker: Consume event
    Worker->>OpenAI: Embed bio text
    alt Success
        OpenAI-->>Worker: 1536-dim vector
        Worker->>PG: UPDATE profiles SET embedding = ?
        Worker->>Kafka: Commit offset
    else Failure after retries
        Worker->>Kafka: Send to Dead Letter Queue
    end
```

**Design notes:**
- Outbox write happens in the *same transaction* as the profile update → no lost events even if the service crashes right after commit.
- Embedding generation is fully decoupled from the write path — profile saves stay fast regardless of OpenAI latency or downtime.
- The embedding write is naturally idempotent — safe to reprocess on consumer crash/retry.
- Notification events (`match.created`, `message.sent`) are published **directly to Kafka**, not via the outbox — a lost push notification is low-stakes and detectable; a lost embedding update silently corrupts search quality. Reserving the heavier durability guarantee for the case that needs it, rather than using it everywhere, is a deliberate scope decision.

---

## 7. Swipe → match → notify → chat flow (polymorphic target)

```mermaid
sequenceDiagram
    participant UserA
    participant SwipeSvc as Swipe Service
    participant Redis
    participant Kafka
    participant ChatSvc as Chat Service
    participant NotifSvc as Notification Service
    participant UserB

    UserA->>SwipeSvc: Swipe right on profile OR group/listing
    SwipeSvc->>Redis: SADD likes:UserA targetId
    SwipeSvc->>Redis: SISMEMBER likes:targetOwner UserA

    alt Reciprocal like exists
        Redis-->>SwipeSvc: true
        SwipeSvc->>SwipeSvc: Insert canonical MATCHES row
        SwipeSvc->>Kafka: Publish match.created
        Kafka->>ChatSvc: Consume match.created
        ChatSvc->>ChatSvc: Create chat room
        Kafka->>NotifSvc: Consume match.created
        NotifSvc->>UserA: Push + in-app notification
        NotifSvc->>UserB: Push + in-app notification
        UserA->>ChatSvc: Open chat (WebSocket)
        UserB->>ChatSvc: Open chat (WebSocket)
    else No reciprocal like yet
        Redis-->>SwipeSvc: false
        SwipeSvc-->>UserA: Swipe recorded, no match yet
    end
```

> For a group target, "reciprocal like" resolves against the group's `OWNER` member (via `group_members`), not every member individually.

---

## 8. Match state transitions

```mermaid
stateDiagram-v2
    [*] --> NoInteraction

    NoInteraction --> Passed: Swipe left
    NoInteraction --> LikedByMe: Swipe right (profile or group)
    NoInteraction --> LikedByOther: Other side swipes right first

    LikedByMe --> Matched: Reciprocal swipe right
    LikedByOther --> Matched: I swipe right back

    Passed --> [*]: Removed from queue

    Matched --> ChatActive: Chat room created + notification sent
    ChatActive --> Archived: Either side unmatches / leaves
    Archived --> [*]
```

---

## 9. Group lifecycle

```mermaid
stateDiagram-v2
    [*] --> Solo: Profile creates group (size 1)

    Solo --> Looking: Invite sent / accepted, 2+ members
    Solo --> Looking: Stays size 1, status LOOKING

    Looking --> HasPlace: Listing posted
    HasPlace --> Looking: Listing removed

    Looking --> Closed: Group disbands
    HasPlace --> Closed: Listing filled / group disbands
    Closed --> [*]
```

A group in `LOOKING` status is swipeable as a "looking for roommate(s)" card. A group in `HAS_PLACE` status is swipeable as a listing (with rent, photos, bedrooms available). Both states use the same `groups`/`group_members` rows — only `status` and the presence of a `listings` row change.

---

## 10. Google Maps integration points

```mermaid
flowchart TB
    subgraph Signup
        AC[Places Autocomplete<br/>Angular signup form] --> PS[Profile / Listing Service<br/>address, lat, lng, place_id]
        PS --> PG1[(Postgres + PostGIS<br/>geography Point)]
    end

    subgraph Matching
        CQ["GET /matching/search<br/>ST_DWithin radius"] --> MJS[Maps JavaScript API<br/>pins + draggable radius circle]
        MJS -.drag re-queries, debounced.-> CQ
        MJS --> DM[Distance Matrix API<br/>travel time per candidate]
    end
```

**Key principle:** Maps JavaScript API is a *visualization layer only*. The authoritative radius/distance check always happens server-side via PostGIS `ST_DWithin` — the client can never spoof who is "in range."

---

## 11. Phased build plan

```mermaid
flowchart TD
    P1["Phase 1 — Spine<br/>Auth, profile CRUD, hard-filter candidates,<br/>swipe, reciprocity, basic chat<br/>~1 week"]
    P2["Phase 2 — Weighted scoring<br/>Normalize structured attrs,<br/>weighted similarity ranking<br/>~3-4 days"]
    P3["Phase 3 — Semantic layer<br/>Spring AI embeddings, pgvector,<br/>outbox/CDC pipeline,<br/>blended score, 'why you matched'<br/>~1-2 weeks"]
    P4["Phase 4 — Maps polish<br/>Places Autocomplete, map view,<br/>Distance Matrix, load testing<br/>~3-5 days"]
    P5["Phase 5 — Groups + Listings<br/>Polymorphic swipe/match,<br/>group lifecycle, listing CRUD,<br/>group compatibility scoring<br/>~1-2 weeks"]
    P6["Phase 6 — Notifications<br/>Kafka consumer, FCM + email,<br/>in-app bell, preferences<br/>~3-5 days"]

    P1 --> P2 --> P3 --> P4 --> P5 --> P6
```

---

## 12. Interview talking points

- **Outbox + CDC reused across two projects** — same pattern, different trigger (search index vs. embedding refresh) — shows pattern recognition, not just tool familiarity.
- **Decoupled write path** — profile saves never block on a third-party API; embedding failures degrade gracefully (ranking quality, not availability).
- **Idempotent consumers** — safe replay on crash/retry, no duplicate side effects.
- **Server-authoritative geospatial filtering** — map UI is cosmetic; PostGIS is the source of truth, closing a client-trust gap many candidates miss.
- **Polymorphic target modeling** — one swipe/match system serves both person-to-person and person-to-group/listing matching, instead of forking into parallel systems. A `CHECK` constraint enforces "exactly one target type" at the database level rather than trusting application code.
- **Deliberate durability tradeoffs** — outbox/CDC for profile embedding events (high cost of silent loss); direct Kafka publish for notification events (low cost of loss, easily detectable). Using the heaviest guarantee everywhere would be over-engineering.
- **Single source of truth for dual-rendered data** — the map pins and ranked list both read from one API response, preventing the two views from silently disagreeing.
- **Group compatibility as a harder scoring problem** — worst-case-member scoring (not naive averaging) reflects that one incompatible roommate affects the whole household; a deliberate extension of the original pairwise algorithm.
- **Measurable claims, not name-drops** — e.g., benchmark PostGIS `GIST` radius queries at 10k–50k synthetic rows with k6/Gatling and quote real p99 latency numbers instead of just naming PostGIS.
