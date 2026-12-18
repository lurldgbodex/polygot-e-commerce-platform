# ADR 0002: Database-per-service vs shared database

## Status

Accepted

## Date

2026-07-03

## Context

The platform has four backend services: Catalog (Go Fiber), Auth/Users (NestJS),
Orders (Spring Boot), and Search (FastAPI). Each service needs persistent storage.
We must decide whether each service owns its own database instance/schema, or
whether all services share a single database instance.

Two options were considered:

**Option A — Shared database, separate schemas**
One Postgres instance, one schema per service (e.g. `catalog`, `auth`, `orders`).
Services connect with separate credentials scoped to their own schema.

**Option B — Database per service**
Each service owns its own Postgres instance (or RDS instance on AWS). No service
can connect to another service's database. Cross-service data access goes through
the owning service's API or event bus only.

A third option — a single schema shared by all services — was considered and
immediately rejected. It creates a single point of failure, a single performance
bottleneck, couples every service's deployment to every other's schema migrations,
and makes it impossible to reason about which service owns which data. It is not
discussed further.

---

## Decision

**Option B: database per service.**

Each of the four services owns its own Postgres instance. No service holds
credentials to another service's database. Cross-service data needs are satisfied exclusively through:

- Synchronous API calls (REST) for request-scoped reads (e.g. Catalog querying
  current stock during a product detail render)
- Asynchronous events (SNS+SQS) for writes that fan out across service boundaries (e.g. `OrderConfirmed` triggering Catalog's inventory decrement)

The Search service additionally runs pgvector as an extension on its own Postgres instance to store product embeddings alongside relational metadata about indexed documents.

---

## Consequences

### What becomes easier

- **Independent deployability.**
  A schema migration on the Orders database has zero risk of locking a table that Catalog is reading. Services deploy, migrate, and roll back independently.
- **Independent scaling.**
  The Catalog database will see the highest read load (product browsing). We can provision a read replica for Catalog without affecting Orders or Auth sizing at all.
- **Fault isolation.**
  An Orders database outage takes down checkout. It does not take down the browse-and-search experience, which can continue serving reads from Catalog and Search. With a shared instance, one service's runaway query can saturate connections for every other service.
- **Clear ownership and schema evolution.**
  Each team (or in this project, each service module) owns its own migrations. There is no cross-service migration coordination problem.
- **Least-privilege by default.**
  Auth credentials never give Orders access to user password hashes, even by accident. Credentials are scoped to one database.

### What becomes harder

- **No cross-service joins.**
  If a feature needs data that spans two services (e.g. an admin view showing an order alongside the full user profile), that join must happen in application code — fetch from Orders, fetch from Auth, combine — rather than in SQL. This produces more application code and more network round trips.
- **Eventual consistency across services.**
  When an order is confirmed and Catalog must decrement inventory, those two writes happen in two separate databases with no distributed transaction spanning them. The saga pattern (ADR 0001) handles coordination, but the window of inconsistency — between the order being confirmed and inventory being decremented — is real and must be acknowledged in product decisions (e.g. brief overselling risk under high concurrency, mitigated by pessimistic reservation before payment).
- **Operational overhead.**
  Four database instances to monitor, back up, patch, and right-size instead of one. Mitigated on AWS by using RDS with automated backups and managed patching. For local development, Docker Compose runs all four as lightweight containers with negligible resource cost.

### Cost note

On AWS, running four `db.t3.micro` RDS instances (appropriate for this project's scale) costs roughly the same as one `db.t3.small`. The operational overhead is real; the cost difference is not material at this scale.

---

## Tradeoff summary

| Dimension              | Shared DB (rejected)    | Database per service (chosen) |
| ---------------------- | ----------------------- | ----------------------------- |
| Cross-service joins    | Easy (SQL)              | Application-level, more code  |
| Independent deploy     | No (migration coupling) | Yes                           |
| Fault isolation        | No                      | Yes                           |
| Scaling flexibility    | No                      | Yes                           |
| Operational burden     | Lower (one instance)    | Higher (four instances)       |
| Data ownership clarity | Weak                    | Strong                        |

---

## Revisit triggers

Reconsider this decision if:

- Operational cost of four RDS instances becomes material (signals: move to Aurora Serverless with per-service schemas as a middle ground)
- The number of cross-service data reads becomes so high that the API-call overhead is measurably impacting latency budgets (signals: introduce a read-model/CQRS projection that denormalises cross-service data into a dedicated query store)
