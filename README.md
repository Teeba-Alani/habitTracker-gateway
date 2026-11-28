# Habit Tracker · gateway and full stack (Group 03)

This repo holds the deployment configuration for the whole Habit Tracker. The application code lives in the team members' repos.

| Local mode | PostgreSQL | Use it for |
|---|---|---|
| [Floci EC2 deployment](aws/README.md#deploy-on-local-floci) | PostgreSQL 16 on a dedicated emulated EC2 instance | The course deployment and infrastructure demo |
| [Docker Compose development stack](#docker-compose-development-stack-git-bash) | PostgreSQL 16 in a Docker container | Quickly testing the frontend, gateway and three services together |

| Part | Owner | Repo | Inside Docker |
|---|---|---|---|
| Website (React, nginx) | whole team | Teeba-Alani/habitTracker-frontend | `frontend` → http://localhost:8080 |
| Gateway / shared service: Cognito sign-up & sign-in, profile, admin, audit log, routing | Adam | adam246898/adam246898-Backend-TimeManagment-Service (`shared-service/`) | `gateway:3000` |
| service-a: Habits | Ahmed | AhmedBelaal/habittracker-habitmanagement-service | `service-a:3001` |
| service-b: Streaks and checklists | Teeba | Teeba-Alani/streaks-service | `service-b:3002` |
| service-c: Time management, Google Calendar | Adam | adam246898/adam246898-Backend-TimeManagment-Service | `service-c:3003` |
| Database | | postgres:16 | `postgres:5432` |
| Local AWS: Cognito, KMS, S3, CloudWatch | | Floci | `floci:4566` |

```
browser ──> frontend (nginx :8080) ──/api──> gateway (:3000) ──X-Internal-Token──> service-a / service-b / service-c
                                                 │                                        │
                                              Cognito (Floci)                        postgres
```

Only the website (8080), the gateway (3000, for the Google Calendar callback) and Floci (4566, to look inside
with the AWS CLI) are opened on your machine, and only on `127.0.0.1`. The services and the database are
reachable only inside the Docker network.

## Docker Compose development stack (Git Bash)

Needs Docker Desktop and Git access to the repos above.

```bash
git clone https://github.com/Teeba-Alani/habitTracker-gateway.git
cd habitTracker-gateway
bash scripts/get-services.sh      # gets the code of every service into ./services (run again later to update)
cp .env.example .env              # first time only, then change the passwords and the internal token
docker compose up --build -d      # first build takes a few minutes
docker compose ps                 # wait until service-a/b/c and gateway say "healthy"
```

Open **http://localhost:8080**, create an account, or sign in as the admin from `.env` (`ADMIN_EMAIL` / `ADMIN_PASSWORD`).

What happens on `up`, in order:

1. `postgres` and `floci` start.
2. `aws-init` creates the Cognito user pool, web client and `admin` group, the KMS key and S3 bucket of
   service-c, and one CloudWatch log group per service (`init/aws-init.sh`). It also creates the Service A 5xx filter and alarm with an SNS action.
3. `migrate-a`, `migrate-b`, `migrate-c`, `migrate-gateway` create each service's tables, then stop.
4. `seed-admin` creates the admin account (nobody can sign up as admin, contract 3.3).
5. `service-a`, `service-b`, `service-c`, `gateway` and `frontend` start.

Every step is safe to run again: restarting keeps all accounts and data (they live in Docker volumes).

## Everyday commands

```bash
docker compose logs -f gateway          # follow one service's log
docker compose restart service-c        # restart one service
bash scripts/get-services.sh && docker compose up --build -d   # pull everyone's latest code and rebuild
docker compose down                     # stop (data is kept)
docker compose down -v                  # stop AND delete all data (fresh start)
```

Port already in use (for example 8080)? Change `FRONTEND_PORT`, `GATEWAY_PORT` or `FLOCI_PORT` in `.env`.
Already have the repos somewhere else? Point to them in `.env`, e.g. `SERVICE_A_CONTEXT=../habits-service`.

## Floci EC2 deployment

Run the [CloudFormation deployment](aws/README.md#deploy-on-local-floci) against local Floci for the course demo. PostgreSQL runs on its own emulated EC2 instance. The app instances run the frontend, gateway and backends using `aws/docker-compose.ec2.yml`. The Service A 5xx alarm uses the shared SNS alerts topic.

## Google Calendar (optional)

Create a *Web application* OAuth client in Google Cloud and enable the Google Calendar API. For Docker Compose, register `http://localhost:3000/api/integrations/google/callback` and put `GOOGLE_CLIENT_ID` and `GOOGLE_CLIENT_SECRET` in the ignored gateway `.env`. For Floci EC2, supply those variables to the [deployment script](aws/README.md#deploy-on-local-floci) and register the browser-reachable callback for that deployment. Then open **Settings → Connect Google Calendar**.

## Security

- `.env` holds every secret and is never committed (`.gitignore`); `.env.example` has placeholders only.
- One random `INTERNAL_TOKEN` is shared by the gateway and the services; the services refuse requests without it.
- The gateway checks every Cognito token (RS256 signature, issuer, client, expiry, signed-out tokens), applies
  roles (admins never see personal habit data), rate limits and account lockout, and writes the audit log.
- `TRUST_PROXY=true` because the website's nginx replaces `X-Forwarded-For` with the real visitor address, so
  rate limits and lockout work per visitor.
- Images run as non-root users. The gateway repo provisions the integrated infrastructure. Service repos can supply additional standalone tooling.
