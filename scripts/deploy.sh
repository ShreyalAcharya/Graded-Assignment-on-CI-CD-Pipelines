#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# deploy.sh - runs ON the EC2 instance.
#
# The pipeline streams this file over SSH (`ssh ... 'bash -s'`) with the
# variables below exported in front of it. You can also run it by hand on the
# instance to reproduce a deployment without the pipeline (see README).
#
# Required:
#   IMAGE_URI         full ECR image, e.g. 123456789012.dkr.ecr.ap-south-1.amazonaws.com/student-registration-app:<git-sha>
#   AWS_REGION        region of the ECR repository
# Optional:
#   CONTAINER_NAME    default: student-registration-app
#   APP_PORT          host port to publish, default: 5000
#   MONGO_URI         MongoDB connection string (e.g. Atlas). If empty, a MongoDB
#                     container with a persistent volume is run on this instance.
#   FLASK_SECRET_KEY  Flask SECRET_KEY. If empty, the existing one is reused or a
#                     random one is generated once.
#
# What it does:
#   1. logs in to ECR with the instance's IAM role (no AWS keys on the box)
#   2. pulls the new image
#   3. stops and removes the running container (remembering its image)
#   4. runs the new container with --restart unless-stopped
#   5. polls /health until it reports status=ok for THIS image version and the
#      container is not crash-looping -> otherwise rolls back and exits 1
# -----------------------------------------------------------------------------
set -Eeuo pipefail

log() { printf '[deploy %s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }

# Use plain `docker` if this user is in the docker group, otherwise sudo.
USE_SUDO=0
dk() {
  if [ "$USE_SUDO" = 1 ]; then sudo docker "$@"; else docker "$@"; fi
}

instance_id() {
  local token
  token=$(curl -fsS -m 2 -X PUT "http://169.254.169.254/latest/api/token" \
            -H "X-aws-ec2-metadata-token-ttl-seconds: 60" 2>/dev/null) || { echo "unknown"; return 0; }
  curl -fsS -m 2 -H "X-aws-ec2-metadata-token: $token" \
    "http://169.254.169.254/latest/meta-data/instance-id" 2>/dev/null || echo "unknown"
}

# $1 = JSON body from /health, $2 = expected version -> 0 if healthy
health_ok() {
  python3 -c 'import json, sys
d = json.loads(sys.argv[1])
sys.exit(0 if d.get("status") == "ok" and d.get("version") == sys.argv[2] else 1)' "$1" "$2" 2>/dev/null
}

ensure_local_mongo() {
  if [ "$(dk inspect -f '{{.State.Running}}' "$MONGO_CONTAINER" 2>/dev/null || true)" != "true" ]; then
    dk rm -f "$MONGO_CONTAINER" >/dev/null 2>&1 || true
    log "Starting MongoDB container '$MONGO_CONTAINER' (data persisted in volume 'student-mongo-data')"
    dk run -d --name "$MONGO_CONTAINER" --restart unless-stopped --network "$NETWORK" \
      -v student-mongo-data:/data/db --log-opt max-size=10m --log-opt max-file=3 \
      mongo:7 --wiredTigerCacheSizeGB 0.25 >/dev/null
  else
    dk network connect "$NETWORK" "$MONGO_CONTAINER" >/dev/null 2>&1 || true
    log "MongoDB container '$MONGO_CONTAINER' already running"
  fi
}

run_container() {
  dk run -d --name "$CONTAINER_NAME" --restart unless-stopped \
    --network "$NETWORK" -p "$APP_PORT:5000" --env-file "$ENV_FILE" \
    --log-opt max-size=10m --log-opt max-file=3 \
    "$1" >/dev/null
}

# Deploy-verification gate: healthy for the expected version AND stable
verify() {
  local want="$1" body state restarts i
  for i in $(seq 1 30); do
    state=$(dk inspect -f '{{.State.Status}}' "$CONTAINER_NAME" 2>/dev/null || echo "missing")
    body=$(curl -fsS -m 4 "http://127.0.0.1:$APP_PORT/health" 2>/dev/null || true)
    if [ -n "$body" ] && health_ok "$body" "$want"; then
      log "/health OK on attempt $i: $body"
      sleep 5   # make sure it does not crash right after the first good answer
      state=$(dk inspect -f '{{.State.Status}}' "$CONTAINER_NAME" 2>/dev/null || echo "missing")
      restarts=$(dk inspect -f '{{.RestartCount}}' "$CONTAINER_NAME" 2>/dev/null || echo "?")
      if [ "$state" = "running" ] && [ "$restarts" = "0" ]; then
        return 0
      fi
      log "Container is not stable (state=$state, restarts=$restarts)"
      return 1
    fi
    log "Waiting for the app... attempt $i/30 (container: $state, /health: ${body:-no answer})"
    sleep 3
  done
  return 1
}

cleanup_old_images() {
  local repo="${IMAGE_URI%:*}" img
  dk images "$repo" --format '{{.Repository}}:{{.Tag}}' | while read -r img; do
    if [ "$img" != "$IMAGE_URI" ] && [ "$img" != "${PREV_IMAGE:-}" ]; then
      dk rmi "$img" >/dev/null 2>&1 || true
    fi
  done
}

main() {
  : "${IMAGE_URI:?IMAGE_URI is required (registry/repository:tag)}"
  : "${AWS_REGION:?AWS_REGION is required}"
  CONTAINER_NAME="${CONTAINER_NAME:-student-registration-app}"
  APP_PORT="${APP_PORT:-5000}"
  NETWORK="${NETWORK:-studentapp-net}"
  MONGO_CONTAINER="${MONGO_CONTAINER:-student-mongo}"
  APP_DIR="${APP_DIR:-$HOME/student-registration-app}"
  ENV_FILE="$APP_DIR/app.env"
  REGISTRY="${IMAGE_URI%%/*}"
  NEW_TAG="${IMAGE_URI##*:}"
  PREV_IMAGE=""

  trap 'log "ERROR: command failed on line $LINENO"' ERR

  command -v docker >/dev/null || { log "Docker is not installed on this instance (see scripts/ec2-bootstrap.sh)"; exit 1; }
  command -v aws >/dev/null    || { log "AWS CLI is not installed on this instance (see scripts/ec2-bootstrap.sh)"; exit 1; }
  docker info >/dev/null 2>&1 || USE_SUDO=1

  local iid; iid=$(instance_id)
  log "Target instance: $iid ($(hostname))"
  log "Deploying image: $IMAGE_URI"

  # 1. Authenticate to ECR using the instance role
  log "Logging in to ECR $REGISTRY"
  aws ecr get-login-password --region "$AWS_REGION" | dk login --username AWS --password-stdin "$REGISTRY" >/dev/null

  # 2. Pull the new image
  log "Pulling image"
  dk pull -q "$IMAGE_URI" >/dev/null

  # 3. Network + database
  dk network inspect "$NETWORK" >/dev/null 2>&1 || dk network create "$NETWORK" >/dev/null
  if [ -z "${MONGO_URI:-}" ]; then
    ensure_local_mongo
    MONGO_URI="mongodb://$MONGO_CONTAINER:27017/studentDB?serverSelectionTimeoutMS=5000"
  else
    log "Using external MongoDB from the MONGO_URI secret"
  fi

  # 4. Runtime config -> env file readable only by this user (never in the image or the repo)
  mkdir -p "$APP_DIR"
  if [ -z "${FLASK_SECRET_KEY:-}" ]; then
    FLASK_SECRET_KEY=$(grep -s '^SECRET_KEY=' "$ENV_FILE" | head -n1 | cut -d= -f2- || true)
    [ -n "$FLASK_SECRET_KEY" ] || FLASK_SECRET_KEY=$(python3 -c 'import secrets; print(secrets.token_hex(32))')
  fi
  ( umask 077; printf 'MONGO_URI=%s\nSECRET_KEY=%s\n' "$MONGO_URI" "$FLASK_SECRET_KEY" > "$ENV_FILE.new" )
  mv "$ENV_FILE.new" "$ENV_FILE"

  # 5. Replace the running container
  if dk container inspect "$CONTAINER_NAME" >/dev/null 2>&1; then
    PREV_IMAGE=$(dk inspect -f '{{.Config.Image}}' "$CONTAINER_NAME")
    log "Stopping and removing current container (was running $PREV_IMAGE)"
    dk stop -t 20 "$CONTAINER_NAME" >/dev/null || true
    dk rm "$CONTAINER_NAME" >/dev/null
  else
    log "No existing container - first deployment on this instance"
  fi
  log "Starting new container '$CONTAINER_NAME' on port $APP_PORT"
  run_container "$IMAGE_URI"

  # 6. Verify (deploy gate)
  if verify "$NEW_TAG"; then
    log "Deployment healthy - $CONTAINER_NAME is running $IMAGE_URI"
    dk ps --filter "name=^${CONTAINER_NAME}$" --format 'table {{.Names}}\t{{.Image}}\t{{.Status}}\t{{.Ports}}'
    cleanup_old_images
    echo "DEPLOY_INSTANCE_ID=$iid"
    echo "DEPLOY_RESULT=success"
    exit 0
  fi

  log "Health check FAILED for $IMAGE_URI - last container logs:"
  dk logs --tail 50 "$CONTAINER_NAME" 2>&1 || true
  if [ -n "$PREV_IMAGE" ] && [ "$PREV_IMAGE" != "$IMAGE_URI" ]; then
    log "Rolling back to previous image $PREV_IMAGE"
    dk rm -f "$CONTAINER_NAME" >/dev/null 2>&1 || true
    run_container "$PREV_IMAGE"
    echo "DEPLOY_ROLLED_BACK_TO=$PREV_IMAGE"
  fi
  echo "DEPLOY_INSTANCE_ID=$iid"
  echo "DEPLOY_RESULT=failure"
  exit 1
}

main "$@"
