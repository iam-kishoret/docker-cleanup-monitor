#!/bin/bash
set -o pipefail

# ============================================================================
# Configuration - all values come from env vars, which come from the Helm
# chart's single values.yaml. Do not hardcode anything here.
# ============================================================================
DOCKER_PATH="${DOCKER_PATH:-/var/lib/docker}"
THRESHOLD="${THRESHOLD:-80}"
CHECK_INTERVAL="${CHECK_INTERVAL:-300}"
LOG_DIR="${LOG_DIR:-/var/log/docker-cleanup}"
LOG_FILE="${LOG_DIR}/cleanup.log"
AUDIT_FILE="${LOG_DIR}/audit.log"
DRY_RUN="${DRY_RUN:-false}"

MAX_LOG_SIZE_KB="${MAX_LOG_SIZE_KB:-10240}"          # rotate at 10MB by default
MAX_CONSECUTIVE_FAILURES="${MAX_CONSECUTIVE_FAILURES:-3}"

ENABLE_EMAIL="${ENABLE_EMAIL:-false}"
EMAIL_TO="${EMAIL_TO:-}"
EMAIL_FROM="${EMAIL_FROM:-docker-cleanup@localhost}"
SMTP_HOST="${SMTP_HOST:-}"
SMTP_PORT="${SMTP_PORT:-587}"
SMTP_USER="${SMTP_USER:-}"
SMTP_PASS="${SMTP_PASS:-}"
SMTP_TLS="${SMTP_TLS:-on}"

PRUNE_IMAGES="${PRUNE_IMAGES:-true}"
PRUNE_CONTAINERS="${PRUNE_CONTAINERS:-true}"
PRUNE_NETWORKS="${PRUNE_NETWORKS:-true}"
PRUNE_VOLUMES="${PRUNE_VOLUMES:-false}"
PRUNE_FORCE="${PRUNE_FORCE:-true}"
PRUNE_BUILD_CACHE="${PRUNE_BUILD_CACHE:-true}"

NODE_NAME="${NODE_NAME:-$(hostname)}"

mkdir -p "$LOG_DIR"
touch "$LOG_FILE" "$AUDIT_FILE"

RUNNING=true
trap 'RUNNING=false; log_info "Received termination signal, shutting down gracefully..."; exit 0' SIGTERM SIGINT

# ============================================================================
# Logging (+ simple size-based rotation so hostPath logs can't grow forever)
# ============================================================================
rotate_if_needed() {
  local file="$1"
  [ -f "$file" ] || return 0
  local size_kb
  size_kb=$(du -k "$file" 2>/dev/null | cut -f1)
  if [ -n "$size_kb" ] && [ "$size_kb" -gt "$MAX_LOG_SIZE_KB" ]; then
    mv "$file" "${file}.1"
    touch "$file"
  fi
}

log_info()  { rotate_if_needed "$LOG_FILE"; echo "[$(date '+%Y-%m-%d %H:%M:%S')] [INFO] $1"  | tee -a "$LOG_FILE"; }
log_warn()  { rotate_if_needed "$LOG_FILE"; echo "[$(date '+%Y-%m-%d %H:%M:%S')] [WARN] $1"  | tee -a "$LOG_FILE"; }
log_error() { rotate_if_needed "$LOG_FILE"; echo "[$(date '+%Y-%m-%d %H:%M:%S')] [ERROR] $1" | tee -a "$LOG_FILE" >&2; }
audit_log() { rotate_if_needed "$AUDIT_FILE"; echo "[$(date '+%Y-%m-%d %H:%M:%S')] [AUDIT] [NODE: $NODE_NAME] $1" >> "$AUDIT_FILE"; }

# ============================================================================
# Startup preflight - fail fast and loud instead of looping silently forever.
# If this exits non-zero, the Pod goes CrashLoopBackOff, which is visible in
# `kubectl get pods` - much better than a healthy-looking pod doing nothing.
# ============================================================================
preflight_check() {
  if ! command -v docker >/dev/null 2>&1; then
    log_error "docker CLI not found in container image"
    exit 1
  fi
  if [ ! -S /var/run/docker.sock ]; then
    log_error "docker.sock not found at /var/run/docker.sock - check hostPath mount and node container runtime (this tool requires dockerd, not containerd)"
    exit 1
  fi
  if ! docker info >/dev/null 2>&1; then
    log_error "docker CLI cannot talk to the daemon via docker.sock - check socket permissions / privileged securityContext"
    exit 1
  fi
  if [ ! -d "$DOCKER_PATH" ]; then
    log_error "DOCKER_PATH ($DOCKER_PATH) does not exist in container - check hostPath mount"
    exit 1
  fi
  log_info "Preflight check passed: docker reachable, $DOCKER_PATH mounted"
}

# ============================================================================
# Docker Stats
# ============================================================================
get_docker_stats() {
  local path="$1"
  if [ ! -d "$path" ]; then
    log_error "Docker path does not exist: $path"
    return 1
  fi

  local usage_output
  usage_output=$(df "$path" 2>/dev/null)
  if [ $? -ne 0 ]; then
    log_error "Failed to get disk usage for $path"
    return 1
  fi

  local usage_percent used available total
  usage_percent=$(echo "$usage_output" | awk 'NR==2 {print $5}' | tr -d '%')
  used=$(echo "$usage_output" | awk 'NR==2 {print $3}')
  available=$(echo "$usage_output" | awk 'NR==2 {print $4}')
  total=$(echo "$usage_output" | awk 'NR==2 {print $2}')

  if ! [[ "$usage_percent" =~ ^[0-9]+$ ]]; then
    log_error "Could not parse disk usage percent from df output"
    return 1
  fi

  echo "{\"usage_percent\": $usage_percent, \"used_kb\": $used, \"available_kb\": $available, \"total_kb\": $total, \"timestamp\": \"$(date -u '+%Y-%m-%dT%H:%M:%SZ')\"}"
}

get_docker_images_count()     { docker images -q 2>/dev/null | wc -l; }
get_docker_containers_count() { docker ps -a -q 2>/dev/null | wc -l; }
get_docker_dangling_count()   { docker images -f "dangling=true" -q 2>/dev/null | wc -l; }

# ============================================================================
# Pruning
# ============================================================================
build_prune_command() {
  local cmd="docker system prune"
  [ "$PRUNE_FORCE" = "true" ] && cmd="$cmd -f"
  [ "$PRUNE_VOLUMES" = "true" ] && cmd="$cmd --volumes"
  echo "$cmd"
}

execute_aggressive_cleanup() {
  log_info "Starting aggressive Docker cleanup..."
  local prune_cmd cleanup_output prune_exit_code dangling
  prune_cmd=$(build_prune_command)

  audit_log "Starting cleanup execution"

  if [ "$DRY_RUN" = "true" ]; then
    log_info "[DRY RUN] Would execute: $prune_cmd"
    cleanup_output="[DRY RUN MODE - No actual cleanup performed]"
  else
    log_info "Executing: $prune_cmd"
    cleanup_output=$(eval "$prune_cmd" 2>&1)
    prune_exit_code=$?
    if [ $prune_exit_code -ne 0 ]; then
      log_error "Prune command failed with exit code: $prune_exit_code"
      audit_log "Prune command failed with exit code: $prune_exit_code"
      echo "$cleanup_output"
      return 1
    fi
  fi
  log_info "Prune output: $cleanup_output"

  if [ "$PRUNE_IMAGES" = "true" ] && [ "$DRY_RUN" = "false" ]; then
    log_info "Removing dangling images..."
    dangling=$(docker images -f "dangling=true" -q)
    [ -n "$dangling" ] && echo "$dangling" | xargs -r docker rmi -f 2>&1 | tee -a "$LOG_FILE"
  fi

  if [ "$PRUNE_BUILD_CACHE" = "true" ] && [ "$DRY_RUN" = "false" ]; then
    log_info "Pruning build cache..."
    docker builder prune -f --all 2>&1 | tee -a "$LOG_FILE"
  fi

  audit_log "Cleanup execution completed"
  echo "$cleanup_output"
  return 0
}

# ============================================================================
# Email
# ============================================================================
configure_and_send_email() {
  local subject="$1" to="$2" body_file="$3"
  local msmtp_config="/tmp/msmtp_config_$$.txt"
  local email_file="/tmp/email_$$.txt"

  cat > "$msmtp_config" << EOF
defaults
auth           on
tls            $SMTP_TLS
tls_trust_file /etc/ssl/certs/ca-certificates.crt
logfile        ${LOG_DIR}/msmtp.log

account        default
host           $SMTP_HOST
port           $SMTP_PORT
from           $EMAIL_FROM
user           $SMTP_USER
password       $SMTP_PASS
EOF
  chmod 600 "$msmtp_config"

  cat > "$email_file" << EOF
To: $to
From: $EMAIL_FROM
Subject: $subject
MIME-Version: 1.0
Content-Type: text/plain; charset=UTF-8

$(cat "$body_file")
EOF

  local result=0
  if msmtp -C "$msmtp_config" -t < "$email_file" 2>&1 | tee -a "$LOG_FILE"; then
    log_info "Email notification sent to: $to"
    audit_log "Email notification sent to: $to"
  else
    log_error "Failed to send email notification"
    audit_log "Failed to send email notification"
    result=1
  fi
  rm -f "$msmtp_config" "$email_file"
  return $result
}

send_plain_alert_email() {
  local subject="$1" message="$2"
  if [ "$ENABLE_EMAIL" != "true" ] || [ -z "$EMAIL_TO" ] || [ -z "$SMTP_HOST" ] || [ -z "$SMTP_USER" ]; then
    return 0
  fi
  local body_file="/tmp/alert_body_$$.txt"
  echo "$message" > "$body_file"
  configure_and_send_email "$subject" "$EMAIL_TO" "$body_file"
  rm -f "$body_file"
}

send_notification_email() {
  local before_stats="$1" after_stats="$2" cleanup_output="$3" execution_time="$4"

  if [ "$ENABLE_EMAIL" != "true" ] || [ -z "$EMAIL_TO" ]; then
    log_info "Email notifications disabled or not configured"
    return 0
  fi
  if [ -z "$SMTP_HOST" ] || [ -z "$SMTP_USER" ]; then
    log_warn "SMTP configuration incomplete. Skipping email notification."
    return 1
  fi

  local subject="Docker Cleanup Report - ${NODE_NAME} - $(date '+%Y-%m-%d %H:%M:%S')"
  local before_usage before_used after_usage after_used freed_kb freed_percent body_file
  before_usage=$(echo "$before_stats" | jq -r '.usage_percent')
  before_used=$(echo "$before_stats" | jq -r '.used_kb')
  after_usage=$(echo "$after_stats" | jq -r '.usage_percent')
  after_used=$(echo "$after_stats" | jq -r '.used_kb')
  freed_kb=$(( before_used - after_used ))
  freed_percent=$(( before_usage - after_usage ))
  body_file="/tmp/email_body_$$.txt"

  cat > "$body_file" << EOF
Docker Cleanup Execution Report
================================
Node: $NODE_NAME
Timestamp: $(date)
Execution Time: ${execution_time}s

DISK USAGE
Before: ${before_usage}% (${before_used}KB used)
After:  ${after_usage}% (${after_used}KB used)
Freed:  ${freed_kb}KB (${freed_percent}% reduction)

CLEANUP OUTPUT
$cleanup_output

RESOURCE COUNTS
Images: $(get_docker_images_count)
Containers: $(get_docker_containers_count)
Dangling Images: $(get_docker_dangling_count)

CONFIG
Threshold=${THRESHOLD}% DockerPath=$DOCKER_PATH Interval=${CHECK_INTERVAL}s DryRun=$DRY_RUN
PruneImages=$PRUNE_IMAGES PruneContainers=$PRUNE_CONTAINERS PruneNetworks=$PRUNE_NETWORKS PruneVolumes=$PRUNE_VOLUMES

Logs: $LOG_FILE | Audit: $AUDIT_FILE
EOF

  configure_and_send_email "$subject" "$EMAIL_TO" "$body_file"
  local result=$?
  rm -f "$body_file"
  return $result
}

# ============================================================================
# One check-and-cleanup cycle
# ============================================================================
CONSECUTIVE_FAILURES=0

run_cycle() {
  local start_time before_stats current_usage cleanup_output cleanup_exit after_stats end_time execution_time

  start_time=$(date +%s)

  before_stats=$(get_docker_stats "$DOCKER_PATH")
  if [ $? -ne 0 ]; then
    CONSECUTIVE_FAILURES=$((CONSECUTIVE_FAILURES + 1))
    log_error "Failed to get Docker stats this cycle (consecutive failures: $CONSECUTIVE_FAILURES)"
    if [ "$CONSECUTIVE_FAILURES" -ge "$MAX_CONSECUTIVE_FAILURES" ]; then
      audit_log "ALERT: $CONSECUTIVE_FAILURES consecutive stat failures on node $NODE_NAME"
      send_plain_alert_email "Docker Cleanup ALERT - ${NODE_NAME}" "Docker Cleanup Monitor on node ${NODE_NAME} has failed to read disk stats for ${CONSECUTIVE_FAILURES} consecutive cycles. Check pod logs immediately."
    fi
    return
  fi
  CONSECUTIVE_FAILURES=0

  current_usage=$(echo "$before_stats" | jq -r '.usage_percent')
  log_info "Current disk usage: ${current_usage}% (threshold: ${THRESHOLD}%)"

  if [ "$current_usage" -gt "$THRESHOLD" ]; then
    log_warn "Disk usage (${current_usage}%) exceeds threshold (${THRESHOLD}%)"
    audit_log "Threshold exceeded: ${current_usage}% > ${THRESHOLD}%"

    cleanup_output=$(execute_aggressive_cleanup)
    cleanup_exit=$?

    sleep 2
    after_stats=$(get_docker_stats "$DOCKER_PATH")
    end_time=$(date +%s)
    execution_time=$((end_time - start_time))

    if [ $cleanup_exit -eq 0 ]; then
      log_info "Cleanup completed successfully in ${execution_time}s"
      audit_log "Cleanup completed successfully in ${execution_time}s"
      send_notification_email "$before_stats" "$after_stats" "$cleanup_output" "$execution_time"
    else
      log_error "Cleanup failed with exit code: $cleanup_exit"
      audit_log "Cleanup failed with exit code: $cleanup_exit"
      send_plain_alert_email "Docker Cleanup FAILED - ${NODE_NAME}" "Cleanup execution failed on node ${NODE_NAME}. Exit code: ${cleanup_exit}. Output: ${cleanup_output}"
    fi
  else
    audit_log "Disk usage OK: ${current_usage}%"
  fi
}

# ============================================================================
# Main
# ============================================================================
log_info "================================"
log_info "Docker Cleanup Monitor Started"
log_info "================================"
log_info "Node: $NODE_NAME | Threshold: ${THRESHOLD}% | Path: $DOCKER_PATH | Interval: ${CHECK_INTERVAL}s | DryRun: $DRY_RUN | Email: $ENABLE_EMAIL"

preflight_check
audit_log "Docker Cleanup Monitor started on node: $NODE_NAME"

while $RUNNING; do
  run_cycle
  sleep "$CHECK_INTERVAL" &
  wait $!
done
