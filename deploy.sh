#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

source "${REPO_ROOT}/lib/common.sh"
source "${REPO_ROOT}/lib/aws.sh"
source "${REPO_ROOT}/lib/ocp.sh"
source "${REPO_ROOT}/lib/cluster.sh"

# Load user config if it exists
if [[ -f "${REPO_ROOT}/config.env" ]]; then
  source "${REPO_ROOT}/config.env"
fi

usage() {
  cat <<EOF
Usage: $(basename "$0") <command> [arguments]

Orchestrates OpenShift cluster provisioning and demo deployments.

Cluster commands:
  cluster create [name]          Provision a new OpenShift cluster via openshift-install
  cluster destroy [name]         Destroy a cluster and clean up AWS resources
  cluster post-install [name]    Run post-install (GitOps + ACM) on an existing cluster
  cluster bootstrap [name]       Bootstrap Argo CD (AppProject, RBAC, root app)
  cluster profiles               List available cluster profiles

Demo commands:
  deploy  <demo>                 Deploy a demo (interactive, step-by-step)
  destroy <demo>                 Tear down a demo
  status  <demo>                 Show current status of a demo

Full pipeline:
  up <demo> [name]               Create cluster + post-install + bootstrap + deploy demo
  down <demo> [name]             Destroy demo + destroy cluster

Other:
  list                           List available demos and profiles

Available demos:
$(list_demos)

Available cluster profiles:
$(list_profiles)

Configuration:
  Copy config.env.example to config.env and fill in your values,
  or let the script prompt you interactively.

Examples:
  $(basename "$0") up hcp-demo                  # full pipeline: cluster + demo
  $(basename "$0") cluster create my-cluster     # just provision a cluster
  $(basename "$0") deploy hcp-demo               # just deploy a demo on existing cluster
  $(basename "$0") down hcp-demo                 # tear down demo + cluster
EOF
  exit 1
}

list_demos() {
  for steps_file in "${REPO_ROOT}"/demos/*/steps.sh; do
    if [[ -f "$steps_file" ]]; then
      local demo_dir
      demo_dir=$(dirname "$steps_file")
      local demo_name
      demo_name=$(basename "$demo_dir")
      (
        source "$steps_file"
        printf "  %-20s %s\n" "$demo_name" "${DEMO_DESCRIPTION:-}"
      )
    fi
  done
}

load_demo() {
  local demo_name=$1
  local steps_file="${REPO_ROOT}/demos/${demo_name}/steps.sh"

  if [[ ! -f "$steps_file" ]]; then
    err "Demo '${demo_name}' not found."
    err "No steps.sh in demos/${demo_name}/"
    echo ""
    echo "Available demos:"
    list_demos
    exit 1
  fi

  source "$steps_file"
}

resolve_cluster_dir() {
  local name="${1:-cluster1}"
  local cluster_dir="${OCP_INSTALL_DIR}/${name}"
  echo "$cluster_dir"
}

cmd_cluster() {
  local subcmd="${1:-}"
  local cluster_name="${2:-}"
  shift 2 2>/dev/null || true

  case "$subcmd" in
    create)
      banner "Create OpenShift Cluster"
      check_prereqs curl aws python3
      check_aws_auth

      prompt_value cluster_name "Cluster name" "cluster1"
      prompt_file PULL_SECRET_FILE "Path to OpenShift pull secret JSON file"

      local cluster_dir
      cluster_dir=$(resolve_cluster_dir "$cluster_name")

      if [[ -f "${cluster_dir}/metadata.json" ]]; then
        err "Cluster directory already exists with a previous install: ${cluster_dir}"
        err "Run 'deploy.sh cluster destroy ${cluster_name}' first, or choose a different name."
        exit 1
      fi

      select_profile
      generate_install_config "$cluster_name" "$cluster_dir"

      if confirm "Create this cluster? (takes 30-45 minutes)"; then
        run_openshift_install "$cluster_dir"
      fi
      ;;
    destroy)
      banner "Destroy OpenShift Cluster"
      check_prereqs aws

      prompt_value cluster_name "Cluster name to destroy" "cluster1"
      local cluster_dir
      cluster_dir=$(resolve_cluster_dir "$cluster_name")
      destroy_cluster "$cluster_dir"
      ;;
    post-install)
      banner "Post-Install"
      check_prereqs oc

      if [[ -n "$cluster_name" ]]; then
        local cluster_dir
        cluster_dir=$(resolve_cluster_dir "$cluster_name")
        if [[ -f "${cluster_dir}/auth/kubeconfig" ]]; then
          export KUBECONFIG="${cluster_dir}/auth/kubeconfig"
          info "Using kubeconfig: ${KUBECONFIG}"
        fi
      fi

      check_oc_login
      run_post_install
      ;;
    bootstrap)
      banner "Bootstrap Argo CD"
      check_prereqs oc

      if [[ -n "$cluster_name" ]]; then
        local cluster_dir
        cluster_dir=$(resolve_cluster_dir "$cluster_name")
        if [[ -f "${cluster_dir}/auth/kubeconfig" ]]; then
          export KUBECONFIG="${cluster_dir}/auth/kubeconfig"
          info "Using kubeconfig: ${KUBECONFIG}"
        fi
      fi

      check_oc_login
      bootstrap_argo
      ;;
    profiles)
      echo "Available cluster profiles:"
      list_profiles
      ;;
    *)
      err "Unknown cluster subcommand: ${subcmd}"
      echo "Valid: create, destroy, post-install, bootstrap, profiles"
      exit 1
      ;;
  esac
}

cmd_up() {
  local demo="${1:-}"
  local cluster_name="${2:-cluster1}"

  [[ -z "$demo" ]] && usage

  banner "Full Pipeline: Cluster + ${demo}"

  load_demo "$demo"

  check_prereqs curl oc aws python3
  check_aws_auth

  prompt_value cluster_name "Cluster name" "cluster1"
  prompt_file PULL_SECRET_FILE "Path to OpenShift pull secret JSON file"

  local cluster_dir
  cluster_dir=$(resolve_cluster_dir "$cluster_name")

  # Step 1: Create cluster (skip if already exists)
  if [[ -f "${cluster_dir}/auth/kubeconfig" ]]; then
    info "Cluster '${cluster_name}' already exists at ${cluster_dir}"
    export KUBECONFIG="${cluster_dir}/auth/kubeconfig"
    if confirm "Skip cluster creation and use existing cluster?"; then
      info "Using existing cluster"
    else
      err "Destroy the existing cluster first: ./deploy.sh cluster destroy ${cluster_name}"
      exit 1
    fi
  else
    select_profile

    # Warn if profile may not be compatible with the demo
    if [[ "${DEMO_REQUIRES_VIRT:-false}" == "true" && -n "${DEMO_RECOMMENDED_PROFILES:-}" ]]; then
      local profile_ok=false
      for p in ${DEMO_RECOMMENDED_PROFILES}; do
        [[ "${CLUSTER_PROFILE}" == "$p" ]] && profile_ok=true
      done
      if [[ "$profile_ok" == "false" ]]; then
        echo ""
        warn "${demo} requires nested virtualization."
        warn "Profile '${CLUSTER_PROFILE}' may use instance types that don't support it."
        warn "Recommended profiles: ${DEMO_RECOMMENDED_PROFILES}"
        if ! confirm "Continue with '${CLUSTER_PROFILE}' anyway?"; then
          exit 0
        fi
      fi
    fi

    generate_install_config "$cluster_name" "$cluster_dir"
    if confirm "Create this cluster? (takes 30-45 minutes)"; then
      run_openshift_install "$cluster_dir"
    else
      exit 0
    fi
  fi

  check_oc_login

  # Step 2: Post-install
  if confirm "Run post-install (GitOps + ACM)?"; then
    run_post_install
  fi

  # Step 3: Bootstrap Argo
  if confirm "Bootstrap Argo CD?"; then
    bootstrap_argo
  fi

  # Step 4: Deploy demo
  if confirm "Deploy ${demo}?"; then
    "${demo//-/_}_preflight"
    "${demo//-/_}_steps"
  fi
}

cmd_down() {
  local demo="${1:-}"
  local cluster_name="${2:-cluster1}"

  [[ -z "$demo" ]] && usage

  banner "Full Teardown: ${demo} + Cluster"

  # Step 1: Destroy demo
  local cluster_dir
  cluster_dir=$(resolve_cluster_dir "$cluster_name")
  if [[ -f "${cluster_dir}/auth/kubeconfig" ]]; then
    export KUBECONFIG="${cluster_dir}/auth/kubeconfig"
  fi

  if oc whoami &>/dev/null; then
    load_demo "$demo"
    "${demo//-/_}_destroy"
  else
    warn "Cannot reach cluster — skipping demo teardown"
  fi

  # Step 2: Destroy cluster
  if confirm "Also destroy the underlying cluster '${cluster_name}'?"; then
    destroy_cluster "$cluster_dir"
  fi
}

COMMAND="${1:-}"
shift 2>/dev/null || true

case "$COMMAND" in
  cluster)
    cmd_cluster "$@"
    ;;
  deploy)
    DEMO="${1:-}"
    [[ -z "$DEMO" ]] && usage
    load_demo "$DEMO"
    "${DEMO//-/_}_preflight"
    "${DEMO//-/_}_steps"
    ;;
  destroy)
    DEMO="${1:-}"
    [[ -z "$DEMO" ]] && usage
    load_demo "$DEMO"
    check_prereqs oc
    check_oc_login
    "${DEMO//-/_}_destroy"
    ;;
  status)
    DEMO="${1:-}"
    [[ -z "$DEMO" ]] && usage
    load_demo "$DEMO"
    check_prereqs oc
    "${DEMO//-/_}_status"
    ;;
  up)
    cmd_up "$@"
    ;;
  down)
    cmd_down "$@"
    ;;
  list)
    echo ""
    echo "Available demos:"
    list_demos
    echo ""
    echo "Available cluster profiles:"
    list_profiles
    ;;
  *)
    usage
    ;;
esac
