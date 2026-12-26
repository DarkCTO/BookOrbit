# BookOrbit

Self-hosted BookOrbit stack: Docker Compose deployment (app + PostgreSQL/pgvector),
optional Kokoro TTS and read-aloud worker profiles, plus a headless setup script.

## Files

| File | Purpose |
|---|---|
| `docker-compose.yml` | App, Postgres, optional Kokoro TTS and read-aloud worker services |
| `.env.example` | Full configuration template — copy to `.env` and fill in secrets |
| `setup.sh` | Idempotent teardown + rebuild + headless setup (admin, library, dock, scan) |

## Quick start

```bash
cp .env.example .env
# edit .env: set POSTGRES_PASSWORD, JWT_SECRET, SETUP_BOOTSTRAP_TOKEN,
# BOOKS_HOST_PATH and APP_URL (generate secrets with: openssl rand -hex 32)

mkdir -p books          # or point BOOKS_HOST_PATH at your library root

./setup.sh              # or manually: docker compose up -d
```

`setup.sh` tears the stack down, wipes the database, starts it, creates the admin
account via the setup bootstrap token, creates a library, enables the book dock,
and triggers the first scan. Override settings via environment:

```bash
ADMIN_USER=myadmin ADMIN_PASSWORD=... ./setup.sh
```

## Optional profiles

- TTS: `docker compose --profile tts up -d`
- Read-aloud: set `COMPOSE_PROFILES=read-aloud` in `.env` and configure
  `READ_ALOUD_WORKER_TOKEN` (see comments in `.env.example`).

## Notes

- `.env` holds secrets and is gitignored; `data/` holds runtime state and is ignored.
- Sensitive values can be supplied via `_FILE`-suffixed mounted secrets instead of
  direct values (see `.env.example`).