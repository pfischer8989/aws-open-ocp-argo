#!/usr/bin/env bash
# Shared helpers for deploy.sh — colors, prompts, prerequisite checks.

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

banner() {
  echo ""
  echo -e "${BLUE}${BOLD}=====================================================================${NC}"
  echo -e "${BLUE}${BOLD}  $1${NC}"
  echo -e "${BLUE}${BOLD}=====================================================================${NC}"
  echo ""
}

step_header() {
  local step_num=$1; shift
  local total=$1; shift
  echo ""
  echo -e "${CYAN}${BOLD}--- Step ${step_num}/${total}: $* ---${NC}"
  echo ""
}

info()    { echo -e "${GREEN}==> $*${NC}"; }
warn()    { echo -e "${YELLOW}WARNING: $*${NC}"; }
err()     { echo -e "${RED}ERROR: $*${NC}" >&2; }
confirm() {
  local msg="${1:-Continue?}"
  echo ""
  echo -en "${YELLOW}${BOLD}${msg} [y/N] ${NC}"
  read -r reply
  [[ "$reply" =~ ^[Yy]$ ]]
}

prompt_value() {
  local var_name=$1
  local description=$2
  local default=${3:-}
  local current_val="${!var_name:-}"

  if [[ -n "$current_val" ]]; then
    return 0
  fi

  if [[ -n "$default" ]]; then
    echo -en "${YELLOW}${description} [${default}]: ${NC}"
  else
    echo -en "${YELLOW}${description}: ${NC}"
  fi
  read -r input
  input="${input:-$default}"

  if [[ -z "$input" ]]; then
    err "${description} is required"
    return 1
  fi

  eval "$var_name='$input'"
}

prompt_file() {
  local var_name=$1
  local description=$2
  local current_val="${!var_name:-}"

  if [[ -n "$current_val" && -f "$current_val" ]]; then
    return 0
  fi

  while true; do
    echo -en "${YELLOW}${description}: ${NC}"
    read -r -e input
    input=$(eval echo "$input")
    if [[ -f "$input" ]]; then
      eval "$var_name='$input'"
      return 0
    fi
    err "File not found: $input"
  done
}

check_prereqs() {
  local missing=0
  for cmd in "$@"; do
    if ! command -v "$cmd" &>/dev/null; then
      err "Required command not found: ${cmd}"
      missing=1
    fi
  done
  if [[ "$missing" -eq 1 ]]; then
    exit 1
  fi
}

check_oc_login() {
  if ! oc whoami &>/dev/null; then
    err "Not logged in to OpenShift. Run 'oc login' first."
    exit 1
  fi
  info "Logged in as: $(oc whoami)"
  info "Cluster: $(oc whoami --show-server)"
}

check_aws_auth() {
  if ! aws sts get-caller-identity &>/dev/null; then
    err "AWS credentials not configured. Run 'aws configure' or set AWS_* env vars."
    exit 1
  fi
  info "AWS identity: $(aws sts get-caller-identity --query 'Arn' --output text)"
}

detect_cluster_info() {
  INFRA_NAME=$(oc get infrastructure cluster -o jsonpath='{.status.infrastructureName}')
  BASE_DOMAIN=$(oc get dns cluster -o jsonpath='{.spec.baseDomain}' 2>/dev/null || true)
  APPS_DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null || true)
  AWS_REGION=$(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.aws.region}' 2>/dev/null || true)

  info "Infrastructure: ${INFRA_NAME}"
  info "Base domain:    ${BASE_DOMAIN}"
  info "Apps domain:    ${APPS_DOMAIN}"
  info "AWS region:     ${AWS_REGION}"
}

wait_for_resource() {
  local resource=$1
  local condition=$2
  local timeout=${3:-600}
  local ns_flag=""
  if [[ $# -ge 4 ]]; then
    ns_flag="-n $4"
  fi

  info "Waiting for ${resource} (condition=${condition}, timeout=${timeout}s)..."
  if oc wait ${ns_flag} "${resource}" --for="${condition}" --timeout="${timeout}s" 2>/dev/null; then
    info "${resource} is ready"
    return 0
  else
    warn "${resource} not ready after ${timeout}s"
    return 1
  fi
}
