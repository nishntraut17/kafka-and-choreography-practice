# Roommate Matcher — API Design

Base path convention: `/api/v1/{service}`. All endpoints behind the API Gateway, JWT in `Authorization: Bearer <token>` unless marked public.

---

## 1. Auth Service

| Method | Path | Description | Auth |
|---|---|---|---|
| POST | `/api/v1/auth/register` | Create account (email, password) | Public |
| POST | `/api/v1/auth/login` | Returns JWT access + refresh token | Public |
| POST | `/api/v1/auth/refresh` | Exchange refresh token for new access token | Public |
| POST | `/api/v1/auth/logout` | Invalidate refresh token | Required |

**POST /auth/register**
```json
// Request
{
  "email": "nishant@example.com",
  "password": "••••••••",
  "phone": "+919876543210"
}
// Response 201
{
  "userId": "uuid",
  "email": "nishant@example.com"
}
```

**POST /auth/login**
```json
// Response 200
{
  "accessToken": "eyJ...",
  "refreshToken": "eyJ...",
  "expiresIn": 900
}
```

---

## 2. Profile Service

| Method | Path | Description | Auth |
|---|---|---|---|
| POST | `/api/v1/profiles` | Create profile (post-registration) | Required |
| GET | `/api/v1/profiles/me` | Get own profile | Required |
| GET | `/api/v1/profiles/{id}` | Get another user's profile (limited fields) | Required |
| PUT | `/api/v1/profiles/me` | Update own profile | Required |
| PATCH | `/api/v1/profiles/me/visibility` | Pause/resume visibility in matching | Required |
| DELETE | `/api/v1/profiles/me` | Soft-delete profile | Required |

**POST /profiles** — creates the profile; `placeId`/`lat`/`lng` come from Google Places Autocomplete on the client, so no separate geocoding round-trip is needed.
```json
// Request
{
  "displayName": "Nishant",
  "gender": "MALE",
  "genderPreference": "ANY",
  "dateOfBirth": "1999-04-12",
  "bio": "Backend engineer, early riser, clean freak, into cricket and cooking.",
  "budgetMin": 15000,
  "budgetMax": 25000,
  "moveInDate": "2026-08-01",
  "location": {
    "lat": 19.1197,
    "lng": 72.8468,
    "placeId": "ChIJ...",
    "formattedAddress": "Andheri West, Mumbai, Maharashtra",
    "locality": "Andheri West"
  },
  "lifestyle": {
    "cleanlinessLevel": 5,
    "sleepSchedule": "EARLY_BIRD",
    "smoking": false,
    "drinking": "SOCIALLY",
    "pets": false,
    "petFriendly": true,
    "socialLevel": 3,
    "noiseTolerance": 2,
    "guestsFrequency": "SOMETIMES",
    "foodPreference": "VEG",
    "workSchedule": "HYBRID"
  }
}
// Response 201
{
  "profileId": "uuid",
  "createdAt": "2026-06-20T10:00:00Z"
}
```

> Internally: this write inserts into `profiles` **and** `outbox` (event `PROFILE_CREATED`) in a single transaction. The response returns immediately — embedding generation happens asynchronously (see §6).

**GET /profiles/{id}** — public-facing view (no embedding, no contact info until matched):
```json
{
  "profileId": "uuid",
  "displayName": "Nishant",
  "bio": "Backend engineer, early riser...",
  "locality": "Andheri West",
  "budgetMin": 15000,
  "budgetMax": 25000,
  "moveInDate": "2026-08-01",
  "lifestyle": { "cleanlinessLevel": 5, "sleepSchedule": "EARLY_BIRD", "...": "..." },
  "distanceMeters": 3200
}
```

---

## 3. Group Service

| Method | Path | Description | Auth |
|---|---|---|---|
| POST | `/api/v1/groups` | Create a group (solo, or invite others) | Required |
| POST | `/api/v1/groups/{id}/invite` | Invite a profile to join | Required (must be OWNER) |
| POST | `/api/v1/groups/{id}/join` | Accept invite, join group | Required |
| GET | `/api/v1/groups/{id}` | Get group + members | Required |
| PATCH | `/api/v1/groups/{id}/status` | Set LOOKING / HAS_PLACE / CLOSED | Required (OWNER) |

**POST /groups**
```json
// Request — start solo (default), upgradeable later as people join
{ "status": "LOOKING" }
// Response 201
{ "groupId": "uuid", "members": [{ "profileId": "uuid", "role": "OWNER" }] }
```

> A profile may belong to at most one active group at a time — enforced in the service layer. Going from "solo searching" to "3 of us need a 4th" is just adding members to the same group; no migration of swipes/matches needed since they already point at `group_id`.

---

## 4. Listing Service

| Method | Path | Description | Auth |
|---|---|---|---|
| POST | `/api/v1/listings` | Post a listing for a group (flips group to HAS_PLACE) | Required (OWNER) |
| GET | `/api/v1/listings/{id}` | Get listing details | Required |
| PUT | `/api/v1/listings/{id}` | Update listing | Required (OWNER) |
| DELETE | `/api/v1/listings/{id}` | Remove listing (group reverts to LOOKING) | Required (OWNER) |

**POST /listings**
```json
// Request
{
  "groupId": "uuid",
  "location": { "lat": 19.1197, "lng": 72.8468, "placeId": "ChIJ...", "formattedAddress": "Andheri West, Mumbai" },
  "rentPerPerson": 18000,
  "bedroomsAvailable": 1,
  "availableFrom": "2026-08-01",
  "photos": ["https://..."],
  "description": "2BR with one spare room, near Andheri metro."
}
// Response 201
{ "listingId": "uuid" }
```

---

## 5. Matching Service — combined geo + vibe search

| Method | Path | Description | Auth |
|---|---|---|---|
| GET | `/api/v1/matching/search` | **Single endpoint** for the map view — backs both the ranked card list and map pins | Required |
| GET | `/api/v1/matching/candidates` | Legacy/simple ranked queue (no map, daily cached) — kept for a lightweight list-only client | Required |
| GET | `/api/v1/matching/candidates/{id}/explain` | "Why you matched" breakdown | Required |

**GET /matching/search?lat=19.07&lng=72.87&radiusKm=2.5&filter=top_matches**

`filter` mirrors the mockup's pill toggles: `top_matches` (default, sorted by score) | `has_apartment` (groups with HAS_PLACE only) | `looking` (profiles/groups with LOOKING only).

```json
// Response 200 — one ranked array drives both the list panel and the map pins
{
  "center": { "lat": 19.07, "lng": 72.87 },
  "radiusKm": 2.5,
  "results": [
    {
      "resultType": "PROFILE",
      "targetId": "uuid",
      "displayName": "Jordan",
      "age": 26,
      "lat": 19.080, "lng": 72.860,
      "distanceMeters": 1450,
      "compatibilityScore": 98.0,
      "tags": ["Non-smoker", "Early Bird"],
      "summary": "Looking for a place in SOMA"
    },
    {
      "resultType": "LISTING",
      "targetId": "uuid",
      "groupId": "uuid",
      "lat": 19.060, "lng": 72.880,
      "distanceMeters": 2100,
      "compatibilityScore": 88.0,
      "rentPerPerson": 1200,
      "bedroomsAvailable": 1,
      "summary": "Has 2BR in Mission Dist."
    }
  ],
  "totalCount": 14
}
```

> Frontend renders `results` twice — once as cards (left panel), once as map pins (`% ` badge on each pin) — from this single array. Never issue a separate API call for the map; that's the bug that lets list and map disagree. Dragging the radius circle on the map debounces (~400ms after drag stops) then re-calls this same endpoint with updated `lat/lng/radiusKm`.

---

## 6. Notification Service (internal — Kafka consumer, no public REST surface beyond preferences)

| Method | Path | Description | Auth |
|---|---|---|---|
| GET | `/api/v1/notifications` | List in-app notifications (bell icon) | Required |
| PATCH | `/api/v1/notifications/{id}/read` | Mark as read | Required |
| PUT | `/api/v1/notifications/preferences` | Toggle push/email per event type | Required |

**Consumes (Kafka):** `match.created`, `message.sent`, `group.invite.received`
**Dispatches to:** FCM (push), email (transactional, e.g. SES/SendGrid), and writes a row for the in-app bell icon.

```json
// GET /notifications response
{
  "notifications": [
    { "id": "uuid", "type": "MATCH_CREATED", "title": "You matched with Jordan!", "read": false, "createdAt": "2026-06-20T10:00:00Z" }
  ],
  "unreadCount": 1
}
```

---

## 7. Swipe Service (updated — polymorphic target)

| Method | Path | Description | Auth |
|---|---|---|---|
| POST | `/api/v1/swipes` | Record a like/pass on a profile **or** a group/listing | Required |
| GET | `/api/v1/swipes/matches` | List all active matches | Required |
| DELETE | `/api/v1/swipes/matches/{matchId}` | Unmatch | Required |

**POST /swipes**
```json
// Request — exactly one of targetProfileId / targetGroupId
{ "targetProfileId": "uuid", "action": "LIKE" }
// or
{ "targetGroupId": "uuid", "action": "LIKE" }

// Response 200 — mutual match
{
  "matched": true,
  "matchId": "uuid",
  "matchedWith": { "type": "PROFILE", "targetId": "uuid", "displayName": "Jordan" }
}
```

> Internally: writes to `swipes` (Postgres) + `SADD likes:{swiperProfileId} {targetId}` (Redis). For a group target, reciprocity is "did the group's OWNER already like me back" — checked via `group_members` join, same Redis set keyed by the owner's profile id. On match: insert canonical `matches` row, publish `match.created` to Kafka — consumed by both Chat Service (creates room) and Notification Service (pushes alert).

---

## 8. Chat Service

| Method / Protocol | Path | Description | Auth |
|---|---|---|---|
| GET | `/api/v1/chat/matches/{matchId}/messages` | Paginated message history | Required |
| WS | `/ws/chat` (STOMP) | Real-time messaging | Required (JWT in CONNECT frame) |

**STOMP destinations:**
- Client subscribes: `/user/queue/messages`
- Client sends: `/app/chat.send` with `{ matchId, content }`
- Server broadcasts to: `/topic/match.{matchId}`

**GET /chat/matches/{matchId}/messages?page=0&size=30**
```json
{
  "messages": [
    { "messageId": "uuid", "senderId": "uuid", "content": "Hey!", "sentAt": "2026-06-20T10:05:00Z" }
  ],
  "totalPages": 1
}
```

---

## 9. Embedding Worker (internal — not exposed via gateway)

Kafka consumer, not a REST API. Documented here for completeness.

- **Consumes:** topic `profile.updated` (payload: `{ profileId, bio }`)
- **Calls:** OpenAI `text-embedding-3-small`
- **Writes:** `UPDATE profiles SET embedding = ?, embedding_updated_at = now() WHERE id = ?`
- **On failure (after Resilience4j retry exhaustion):** publish to `profile.embedding.dlq` topic for manual replay
- **Idempotency:** the update is naturally idempotent — safe to reprocess the same event

---

## 10. Error response convention (all services)

```json
{
  "timestamp": "2026-06-20T10:00:00Z",
  "status": 400,
  "error": "VALIDATION_ERROR",
  "message": "budgetMin must be less than budgetMax",
  "path": "/api/v1/profiles"
}
```

| Status | Used for |
|---|---|
| 400 | Validation errors |
| 401 | Missing/invalid JWT |
| 403 | Valid JWT, insufficient permission (e.g. viewing a non-matched profile's contact info) |
| 404 | Resource not found |
| 409 | Conflict (e.g. duplicate swipe, profile already exists for user) |
| 422 | Semantically invalid (e.g. radius search with no location set) |
| 429 | Rate limited (swipe spam protection) |
| 503 | Downstream dependency unavailable (e.g. embedding worker circuit open — does not block core flows) |

---

## 11. Rate limiting (Gateway-level)

| Endpoint pattern | Limit | Rationale |
|---|---|---|
| `POST /swipes` | 100/hour per user | Prevent swipe-spam abuse |
| `POST /auth/login` | 5/min per IP | Brute-force protection |
| `GET /matching/search` | 20/min per user | Map drag re-queries; debounced client-side but still capped server-side |
| `GET /matching/candidates` | 10/min per user | Queue is cached anyway; protects PostGIS/pgvector fallback path |
| `POST /groups/{id}/invite` | 20/hour per user | Prevent invite spam |
