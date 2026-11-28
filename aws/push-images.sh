#!/bin/bash
# Builds the five images from ./services (run scripts/get-services.sh first) and pushes them to the
# stack's ECR repositories, tagged "latest" and with the git commit of the gateway repo.
#   bash aws/push-images.sh floci | aws
set -euo pipefail
export MSYS_NO_PATHCONV=1 AWS_PAGER=""
cd "$(dirname "$0")/.."
export AWS_REGION=us-east-1
case "${1:-}" in
  floci) export AWS_ENDPOINT_URL=${AWS_ENDPOINT_URL:-http://localhost:4566} AWS_ACCESS_KEY_ID=test AWS_SECRET_ACCESS_KEY=test ;;
  aws) unset AWS_ENDPOINT_URL ;;
  *) echo "usage: bash aws/push-images.sh floci|aws"; exit 1 ;;
esac
PROJECT=${PROJECT:-habit-tracker}
TAG=$(git rev-parse --short HEAD)

uri() { aws ecr describe-repositories --repository-names "$PROJECT/$1" --query 'repositories[0].repositoryUri' --output text; }
REGISTRY=$(uri gateway); REGISTRY=${REGISTRY%%/*}
# Floci serves its registry on localhost:<port>; Docker can push there without TLS.
if [ "$1" = floci ]; then REGISTRY=${FLOCI_REGISTRY:-localhost:5100}; fi
aws ecr get-login-password | docker login --username AWS --password-stdin "$REGISTRY" >/dev/null
echo "registry: $REGISTRY   tag: $TAG"

build_push() { # name, context
  local image="$REGISTRY/$PROJECT/$1"
  docker build -q -t "$image:latest" -t "$image:$TAG" "$2" >/dev/null
  docker push -q "$image:latest" >/dev/null
  docker push -q "$image:$TAG" >/dev/null
  echo "pushed $image:$TAG"
}
build_push gateway   services/service-c/shared-service
build_push service-a services/service-a
build_push service-b services/service-b
build_push service-c services/service-c
build_push frontend  services/frontend
