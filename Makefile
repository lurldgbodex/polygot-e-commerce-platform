.PHONY: up down logs

# Without a .env, down and logs read .env.example so Compose can still parse the file.
COMPOSE = docker compose $(if $(wildcard .env),,--env-file .env.example)

up: .env
	docker compose up -d --wait

# No prerequisites: an existing .env is never overwritten.
.env:
	cp .env.example .env

down:
	$(COMPOSE) down

logs:
	$(COMPOSE) logs -f
