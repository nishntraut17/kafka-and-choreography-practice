# Roommate Matcher — Design Docs

A Bumble-inspired roommate-matching platform: swipe-based discovery, hybrid (structured + semantic) compatibility scoring, and geospatial candidate filtering.

## Contents

| Doc | Covers |
|---|---|
| [`docs/architecture.md`](docs/architecture.md) | Tech stack, system architecture diagram, polymorphic swipe/match entity model (groups + listings), geo+vibe search flow, embedding pipeline sequence diagram, swipe→match→notify→chat sequence diagram, match + group state transitions, Google Maps integration, phased build plan, interview talking points |
| [`docs/api-design.md`](docs/api-design.md) | Full REST API contract — Auth, Profile, Group, Listing, Matching (incl. combined geo+vibe search), Notification, Swipe, Chat services, error conventions, rate limits |
| [`docs/scoring-algorithm.md`](docs/scoring-algorithm.md) | Compatibility scoring spec — structured similarity formula, semantic cosine similarity via pgvector, combined SQL query, Redis queue structure |
| [`sql/schema.sql`](sql/schema.sql) | Full Postgres DDL — users, profiles (PostGIS + pgvector), outbox, groups, group_members, listings, swipes, matches, messages, with all indexes |

## Quick start (build order)

1. Read `docs/architecture.md` §10 (Phased build plan) first.
2. Run `sql/schema.sql` against a Postgres 15+ instance with `postgis` and `vector` extensions available.
3. Build Phase 1 (spine) against `docs/api-design.md` §1–4, using random-order candidates (skip scoring initially).
4. Layer in `docs/scoring-algorithm.md` for Phase 2 (structured) and Phase 3 (semantic).
5. Add Google Maps integration (Phase 4) per `docs/architecture.md` §8.

## Tech stack at a glance

Angular · Spring Boot · Spring Cloud Gateway · PostgreSQL (PostGIS + pgvector) · Redis · Kafka · Debezium · Spring AI + OpenAI · WebSocket/STOMP · Resilience4j · Prometheus/Grafana/Loki/Tempo · Docker/Kubernetes
