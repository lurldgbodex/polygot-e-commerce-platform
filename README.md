# polygot-e-commerce-platform

An e-commerce platform built to demonstrate senior full-stack and AI software engineering. The v1.0 goal is that a user can register or log in, browse a catalog, search semantically, add items to a cart and check out with a simulated payment.

The design is a monorepo with a Next.js web app behind an API gateway, and four backend services that each own a database: catalog (Go Fiber), auth and users (NestJS), orders and payments (Spring Boot) and AI search (FastAPI with pgvector). Asynchronous communication uses SNS and SQS.

**No service code exists yet.** The repository currently holds the design documents and the local infrastructure (databases and LocalStack).

## Layout

| Path | Contents |
|---|---|
| `apps/web` | Web app (empty) |
| `gateway` | API gateway (empty) |
| `services/catalog`, `services/auth`, `services/orders`, `services/search` | Backend services (empty) |
| `infra/localstack` | LocalStack init script |
| `docs` | Requirements, architecture and decisions |

## Prerequisites

- Docker with Compose v2
- make

## Commands

| Command | What it does |
|---|---|
| `make up` | Creates `.env` from `.env.example` if it is missing, starts everything and waits until it is healthy |
| `make logs` | Follows the logs |
| `make down` | Stops and removes the containers. Database data is kept; SNS and SQS state is not |

`make up` never overwrites an existing `.env`. If `.env.example` gains a variable, add it to your `.env` yourself.

## Ports and databases

All ports are bound to `127.0.0.1`. The values below are the defaults from `.env.example`.

| Compose service | Port | Database | User |
|---|---|---|---|
| `catalog-db` | 5433 | `catalog` | `catalog` |
| `auth-db` | 5434 | `auth` | `auth` |
| `orders-db` | 5435 | `orders` | `orders` |
| `search-db` (pgvector image) | 5436 | `search` | `search` |
| `localstack` (SNS, SQS) | 4566 | none | none |

The passwords in `.env.example` are for local use only.

## Checking the SNS topic

LocalStack creates the `catalog-events` topic on startup. To check it:

```sh
docker compose exec localstack awslocal sns list-topics
```

## Data

Database data is stored in named volumes and survives `make down`. This deletes it:

```sh
docker compose down -v
```

A database user, password and name are applied only when its volume is first created. After changing them, delete the volumes and run `make up` again.

## Documentation

- [Requirements](docs/REQUIREMENTS.md)
- [Architecture](docs/ARCHITECTURE.md)
- [Architecture decision records](docs/adr/)
- [Error response standard](docs/ERROR-RESPONSE-STANDARD.md)
- [Catalog service design](docs/catalog/)
