# Kafka + Choreography Saga — Spring Boot Practice Project

A hands-on project to practice **event-driven microservices** with **Apache Kafka** using the **choreography pattern** — no central orchestrator. Each service listens to events, does its work, and emits a new event. The chain of events *is* the workflow.

This is one of the most commonly discussed designs in mid-level backend interviews, so building it end-to-end is good leverage for a job switch.

---

## 1. The Project: E-Commerce Order Processing

When a customer places an order, five independent services collaborate purely through Kafka events:

| Service | Responsibility | Owns DB |
|---|---|---|
| **Order Service** | Accepts orders, tracks final order state | `order_db` |
| **Inventory Service** | Reserves / releases stock | `inventory_db` |
| **Payment Service** | Charges the customer | `payment_db` |
| **Shipping Service** | Schedules shipment, generates tracking | `shipping_db` |
| **Notification Service** | Sends email / SMS updates | `notification_db` |

Key principle: **database-per-service**. No service touches another service's tables. They only share data through events. `order_id` appears in several tables, but it is a *logical* reference, never a real foreign key across services.

---

## 2. Kafka Topics & Events

Use one topic per domain concept. Keep events small — carry IDs and minimal data, not whole objects.

| Topic | Produced by | Consumed by |
|---|---|---|
| `order-events` | Order | Inventory, Notification |
| `inventory-events` | Inventory | Payment, Order, Notification |
| `payment-events` | Payment | Shipping, Order, Notification |
| `shipping-events` | Shipping | Order, Notification |

**Event types you'll emit:**
`OrderCreated`, `OrderCompleted`, `OrderCancelled`,
`InventoryReserved`, `InventoryInsufficient`, `InventoryReleased`,
`PaymentCompleted`, `PaymentFailed`,
`OrderShipped`.

---

## 3. Workflows to Practice

### Happy path

```mermaid
sequenceDiagram
    participant C as Customer
    participant O as Order Svc
    participant I as Inventory Svc
    participant P as Payment Svc
    participant S as Shipping Svc
    participant N as Notification Svc

    C->>O: POST /orders
    O-->>O: save order (PENDING)
    O->>I: OrderCreated
    I-->>I: reserve stock
    I->>P: InventoryReserved
    P-->>P: charge customer
    P->>S: PaymentCompleted
    S-->>S: create shipment
    S->>O: OrderShipped
    O-->>O: status = COMPLETED
    O->>N: OrderCompleted
    N-->>C: "Your order is on its way"
```

### Compensation path (the saga rollback)

Because there is no orchestrator, **each service must know how to undo itself** when a downstream event signals failure. This is the heart of the choreography saga.

```mermaid
flowchart TD
    A[OrderCreated] --> B{Stock available?}
    B -- No --> X[InventoryInsufficient]
    X --> Z[Order -> CANCELLED]
    B -- Yes --> C[InventoryReserved]
    C --> D{Payment OK?}
    D -- No --> E[PaymentFailed]
    E --> F[InventoryReleased<br/>compensate stock]
    F --> Z
    D -- Yes --> G[PaymentCompleted]
    G --> H[OrderShipped]
    H --> Y[Order -> COMPLETED]
```

Two failure scenarios to implement explicitly:
1. **Out of stock** → Inventory emits `InventoryInsufficient` → Order cancels. Nothing to roll back yet.
2. **Payment declined** → Payment emits `PaymentFailed` → Inventory listens and *releases* the reserved stock (`InventoryReleased`) → Order cancels. This is the compensating transaction.

---

## 4. Database Schema (Mermaid ER Diagram)

Each block belongs to a different service's database. Relationships are drawn **only within** a service. The dashed comments mark logical cross-service references.

```mermaid
erDiagram
    %% ===== Order Service DB =====
    ORDERS ||--o{ ORDER_ITEMS : contains
    ORDERS {
        bigint id PK
        bigint customer_id
        string status "PENDING|COMPLETED|CANCELLED"
        decimal total_amount
        timestamp created_at
        timestamp updated_at
    }
    ORDER_ITEMS {
        bigint id PK
        bigint order_id FK
        bigint product_id
        int quantity
        decimal unit_price
    }

    %% ===== Inventory Service DB =====
    INVENTORY ||--o{ INVENTORY_RESERVATIONS : tracks
    INVENTORY {
        bigint id PK
        bigint product_id
        int available_qty
        int reserved_qty
    }
    INVENTORY_RESERVATIONS {
        bigint id PK
        bigint order_id "logical ref -> ORDERS.id"
        bigint product_id
        int quantity
        string status "RESERVED|RELEASED|CONFIRMED"
        timestamp created_at
    }

    %% ===== Payment Service DB =====
    PAYMENTS {
        bigint id PK
        bigint order_id "logical ref -> ORDERS.id"
        decimal amount
        string status "SUCCESS|FAILED"
        string method "CARD|UPI|NETBANKING"
        string transaction_ref
        timestamp created_at
    }

    %% ===== Shipping Service DB =====
    SHIPMENTS {
        bigint id PK
        bigint order_id "logical ref -> ORDERS.id"
        string address
        string status "CREATED|DISPATCHED|DELIVERED"
        string tracking_number
        timestamp created_at
    }

    %% ===== Notification Service DB =====
    NOTIFICATIONS {
        bigint id PK
        bigint order_id "logical ref -> ORDERS.id"
        bigint customer_id
        string channel "EMAIL|SMS"
        string type "ORDER_PLACED|SHIPPED|CANCELLED"
        string status "SENT|FAILED"
        timestamp sent_at
    }

    %% ===== Transactional Outbox (one per service) =====
    OUTBOX {
        uuid id PK
        string aggregate_type
        bigint aggregate_id
        string event_type
        text payload
        boolean published
        timestamp created_at
    }
```

The `OUTBOX` table is intentionally separate — see the next section.

---

## 5. Build It in Milestones

Don't build all five services at once. Go in order so you actually learn each Kafka concept:

1. **One producer, one consumer.** Order Service emits `OrderCreated`; Inventory Service logs it. Get Kafka + `spring-kafka` wired with Docker Compose (Kafka + Zookeeper/KRaft).
2. **Add real work + a new event.** Inventory reserves stock and emits `InventoryReserved`. Now you have a two-hop chain.
3. **Complete the happy path** through Payment → Shipping → back to Order. Watch the order reach `COMPLETED` driven entirely by events.
4. **Add the compensation path.** Force payment failures and implement `InventoryReleased`. This is where choreography gets real.
5. **Harden it** with the advanced concepts below.

---

## 6. Advanced Concepts Worth Practicing

These separate a toy demo from something you can talk about in an interview:

- **Transactional Outbox Pattern.** Writing to your DB and publishing to Kafka in one atomic step is impossible directly. Instead, write the event into the `OUTBOX` table in the *same DB transaction* as your business change, then a separate poller (or Debezium CDC) publishes it. This guarantees you never "save the order but lose the event."
- **Idempotent consumers.** Kafka delivers *at least once*, so the same event can arrive twice. Store processed event IDs (or use the `order_id` + status check) so reprocessing is a no-op. Critical for Payment — you must not double-charge.
- **Consumer groups & partitions.** Key your messages by `order_id` so all events for one order land on the same partition and stay ordered. Run two instances of a service and watch the group rebalance.
- **Dead Letter Topic (DLT).** Configure `spring-kafka`'s `DefaultErrorHandler` with retries and a DLT so poison messages don't block the partition.
- **Schema management.** Start with JSON; later try Avro + Schema Registry to practice schema evolution (adding a field without breaking old consumers).

---

## 7. Suggested Tech Stack

- **Spring Boot 3** + `spring-kafka`
- **Kafka** via Docker Compose (KRaft mode, no Zookeeper needed)
- **PostgreSQL** per service (separate schemas/containers)
- **Spring Data JPA** for persistence
- **Kafka UI** (provectuslabs/kafka-ui) to watch topics and lag live — very helpful while debugging
- Optional later: **Debezium** for CDC-based outbox, **Schema Registry** for Avro

---

## 8. Stretch Goals

Once the e-commerce flow works, re-implement the *same* business problem as an **orchestration saga** (a central Order Saga coordinator that issues commands and listens for replies). Building both styles back-to-back teaches you exactly when to choose choreography (loose coupling, simple flows) versus orchestration (complex flows, easier to reason about and monitor) — a question that comes up often in system-design interviews.
