# Habit Tracker · gateway and full stack (Group 03)

This repo starts the **whole Habit Tracker** with one command: the website, the gateway, the three services,
the database and local AWS (Floci). It only holds the wiring (Docker Compose); the code lives in each member's repo.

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

## Run it (Git Bash)

Needs Docker Desktop and access to every repo above (Teeba's `streaks-service` is private: ask to be a collaborator).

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
   service-c, and one CloudWatch log group per service (`init/aws-init.sh`).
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

## On AWS

The `aws/` folder deploys the whole system to AWS with one CloudFormation template: VPC, EC2 Auto Scaling
behind a load balancer, CloudFront, API Gateway, WAF, Shield, PostgreSQL on its own EC2 server, IAM, scheduled
snapshots and AWS Backup. See [aws/README.md](aws/README.md).

## Google Calendar (optional)

Create an OAuth client (type *Web application*) in Google Cloud with the redirect URI
`http://localhost:3000/api/integrations/google/callback`, enable the Google Calendar API, put the id and secret in
`.env` (`GOOGLE_CLIENT_ID`, `GOOGLE_CLIENT_SECRET`) and run `docker compose up -d`. Then: Settings → Connect Google Calendar.

## Security

- `.env` holds every secret and is never committed (`.gitignore`); `.env.example` has placeholders only.
- One random `INTERNAL_TOKEN` is shared by the gateway and the services; the services refuse requests without it.
- The gateway checks every Cognito token (RS256 signature, issuer, client, expiry, signed-out tokens), applies
  roles (admins never see personal habit data), rate limits and account lockout, and writes the audit log.
- `TRUST_PROXY=true` because the website's nginx replaces `X-Forwarded-For` with the real visitor address, so
  rate limits and lockout work per visitor.
- Images run as non-root users. Each service's full AWS setup (alarms, IAM least-privilege roles, lifecycle
  rules) is in its own repo; this stack creates only what the services need to start.
