#!/bin/bash
# Gets (or updates) the code of every service into ./services, using YOUR GitHub sign-in
# (Teeba's streaks-service repo is private: you need to be a collaborator).  Run:  bash scripts/get-services.sh
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p services

get() { # folder, repo
  if [ -d "services/$1/.git" ]; then
    echo "updating services/$1"
    git -C "services/$1" pull --ff-only --quiet
  else
    echo "cloning  services/$1"
    git clone --quiet "$2" "services/$1"
  fi
  echo "         $(git -C "services/$1" log --oneline -1)"
}

get service-a https://github.com/AhmedBelaal/habittracker-habitmanagement-service.git   # Habits (Ahmed)
get service-b https://github.com/Teeba-Alani/streaks-service.git                        # Streaks (Teeba)
get service-c https://github.com/adam246898/adam246898-Backend-TimeManagment-Service.git  # Time + shared gateway (Adam)
get frontend  https://github.com/Teeba-Alani/habitTracker-frontend.git                  # Website (whole team)

echo "Done. Next: cp .env.example .env (first time only), then docker compose up --build"
