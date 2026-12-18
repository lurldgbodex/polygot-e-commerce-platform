# ADR 0004: AI search fallback strategy

## Status

Accepted

## Date

2026-07-03

## Context

The Search service (FastAPI + pgvector) provides semantic product search: user queries are embedded using an embedding model (e.g. `text-embedding-3-small` via the OpenAI API), then a nearest-neighbour search over the vector index returns ranked product results.

This introduces two failure modes that a plain database query does not have:

1. **External model dependency**
   The embedding step calls an external API (OpenAI or a self-hosted model). That API can be slow, rate-limited, or unavailable.
2. **Service-level failure**
   The Search service itself (FastAPI container, pgvector instance) can crash or become unreachable.

In either case, the storefront's search bar must still return results. A broken search box on an e-commerce site is a direct, visible revenue loss. it cannot degrade silently or return an error page.

Three options were considered:

**Option A — Return an error to the user when the AI search is unavailable**
Simple to implement. Unacceptable product behaviour — users see a broken search
experience whenever the ML layer has a problem.

**Option B — Full-text search fallback in Postgres**
When the Search service is unreachable or slow, the API gateway (or the calling Next.js server action) falls back to a `tsvector`/`tsquery` full-text search query run directly against the Catalog service's Postgres instance.

**Option C — Cached results fallback**
Cache the most recent successful semantic search results per query and serve stale cache on failure.

Option C was ruled out quickly: it only works for queries that have been seen before, returns results that may be stale (inventory, pricing), and adds a cache layer that complicates the system without solving the cold-start case (first-time or rare queries).

---

## Decision

**Option B: full-text search fallback in Postgres, implemented behind a circuit breaker at the Search service client layer.**

### Mechanism

1. The Next.js server action (or BFF layer) calls the Search service with a **hard timeout of 800ms**. This is chosen to keep end-to-end search latency within the [p95 < 1s budget](../REQUIREMENTS.md#non-functional-requirements-nfr) even when fallback path overhead is included.
2. The Search service client wraps the call in a **circuit breaker** with the following configuration:
   - Closed (normal): requests flow to the AI search path.
   - Open (tripped): after 3 consecutive failures or timeouts, the breaker opens. All requests skip the AI path entirely and go directly to fallback for a 30-second cooldown window, avoiding thundering-herd retries against a service that is already struggling.
   - Half-open: after cooldown, one probe request is allowed through. If it succeeds, the breaker closes. If it fails, it re-opens for another 30 seconds.
3. On any of: timeout, circuit open, HTTP 5xx from Search — the caller executes the
   **fallback query** against Catalog's Postgres:
   ```sql
   SELECT id, name, description, price, image_url
   FROM products
   WHERE to_tsvector('english', name || ' ' || description)
     @@ plainto_tsquery('english', $1)
     AND in_stock = true
   ORDER BY ts_rank(
     to_tsvector('english', name || ' ' || description),
     plainto_tsquery('english', $1)
   ) DESC
   LIMIT 20;
   ```
   A `GIN` index on the `tsvector` column is created at migration time so this query never does a full table scan.
4. The response to the client **always includes a flag** indicating which path was served:
   ```json
   { "results": [...], "search_mode": "semantic" | "keyword" }
   ```
   The storefront may optionally surface "showing keyword results" to the user. More importantly, this flag is logged on every response so we can measure fallback rate in Grafana and alert if it exceeds a threshold (see below).

### What the Search service itself does on embedding failure

If the Search service receives a query but the embedding API call fails (network error, rate limit, timeout from OpenAI):

- It returns HTTP **503 with `Retry-After: 5`** and a machine-readable body:
  ```json
  { "error": "embedding_unavailable", "fallback_recommended": true }
  ```
- It does **not** attempt a fallback itself — the caller owns the fallback decision. The Search service's job is to be honest about its own health, not to silently degrade into a different kind of service.

---

## Consequences

### What becomes easier

- **Search is never broken from the user's perspective.** The worst visible outcome is keyword-quality results instead of semantic results, not an error state.
- **The failure mode is observable and alertable.** The `search_mode` flag in every response means Grafana can show "% of searches served by fallback" as a real metric. We alert at 10% fallback rate over 5 minutes — that's the signal that something is wrong with the AI layer, separate from user-facing errors.
- **The circuit breaker protects Catalog.** Without it, a slow Search service causes every search request to wait 800ms before falling back, multiplying the load on Catalog during an already-degraded period. The open-circuit state short-circuits that wait.
- **Fallback quality is testable independently.** Full-text search can be evaluated on its own golden query set, separate from the semantic eval set, so we know the floor quality before relying on it in production.

### What becomes harder

- **Two search paths to maintain.** The `tsvector` index and the Postgres fallback query must be kept in sync with schema changes. If a `products` column is renamed, both the ORM model and the fallback query SQL must be updated.
- **Circuit breaker state is in-process.** If the Next.js server action (or BFF) runs across multiple instances, each instance has its own circuit breaker state. Instance A may have an open circuit while instance B still sends traffic to the struggling Search service. Acceptable at this scale. Mitigation if it becomes a problem: move circuit breaker state to Redis (shared across instances).
- **Two eval sets to maintain.** The semantic search golden set and the keyword fallback golden set are separate artifacts with separate maintenance burden. Accepted as the cost of operating two search paths safely.

---

## Observability requirements this decision creates

These must be implemented alongside the feature — not after:

| Signal                 | Implementation                                            | Alert threshold  |
| ---------------------- | --------------------------------------------------------- | ---------------- |
| Fallback rate          | `search_mode` label on `search_requests_total` counter    | > 10% over 5 min |
| Circuit breaker state  | Gauge metric `search_circuit_state` (0=closed, 1=open)    | Any open event   |
| Embedding API latency  | Histogram in Search service, `embedding_duration_seconds` | p95 > 500ms      |
| Fallback query latency | Histogram in Catalog, `fallback_search_duration_seconds`  | p95 > 200ms      |

---

## Eval requirements this decision creates

Before shipping the Search service:

1. A **semantic golden set**: 20 representative queries with expected top-5 product results. Measure precision@5. Baseline must be ≥ 0.70 before launch.
2. A **keyword fallback golden set**: the same 20 queries evaluated against the `tsvector` path. Expected to score lower (acceptable floor: ≥ 0.45 precision@5). The gap between the two is the quantified cost of falling back — it should be known and consciously accepted, not discovered in a post-incident review.

---

## Revisit triggers

Reconsider this decision if:

- Fallback rate consistently exceeds 1% in steady state (signals: the embedding model or Search service is too fragile; evaluate self-hosting the embedding model to remove the external API dependency)
- The semantic/keyword precision gap closes (signals: full-text search may be sufficient; the AI layer may not be earning its operational cost)
- Search query volume grows to the point where the fallback query impacts Catalog's read latency budget (signals: introduce a dedicated read replica for Catalog, or move the fallback index into its own lightweight search store)
