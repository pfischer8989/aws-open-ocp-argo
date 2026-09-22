#!/usr/bin/env bash
# Cluster provisioning — openshift-install wrapper + post-install (GitOps, ACM).

CLUSTER_PROFILES_DIR="${REPO_ROOT}/cluster-profiles"
OCP_INSTALL_DIR="${OCP_INSTALL_DIR:-${HOME}/ocp-clusters}"
OCP_BIN_CACHE="${OCP_BIN_CACHE:-${HOME}/.local/ocp-bins}"
OCP_MIRROR_BASE="https://mirror.openshift.com/pub/openshift-v4/clients/ocp"

list_profiles() {
  for f in "${CLUSTER_PROFILES_DIR}"/*.yaml; do
    [[ -f "$f" ]] || continue
    local name description
    name=$(basename "$f" .yaml)
    description=$(grep '^# description:' "$f" | sed 's/^# description: //' || echo "")
    printf "  %-20s %s\n" "$name" "$description"
  done
}

resolve_ocp_version() {
  local version=$1

  # Channels like "stable-4.17" or "latest-4.18" resolve to a concrete version
  # by checking the release.txt on the mirror
  if [[ "$version" =~ ^(stable|latest|fast|candidate)-[0-9] ]]; then
    info "Resolving channel '${version}' to a concrete version..."
    local resolved
    resolved=$(curl -sL "${OCP_MIRROR_BASE}/${version}/release.txt" \
      | grep '^Name:' | awk '{print $2}')
    if [[ -z "$resolved" ]]; then
      err "Could not resolve channel '${version}'"
      return 1
    fi
    info "Resolved: ${version} -> ${resolved}"
    echo "$resolved"
  else
    echo "$version"
  fi
}

ensure_openshift_install() {
  local version=$1
  local bin_dir="${OCP_BIN_CACHE}/${version}"
  local bin_path="${bin_dir}/openshift-install"

  if [[ -x "$bin_path" ]]; then
    info "Using cached openshift-install ${version}"
    OPENSHIFT_INSTALL="$bin_path"
    return 0
  fi

  info "Downloading openshift-install ${version}..."
  mkdir -p "$bin_dir"

  local arch="linux"
  if [[ "$(uname -s)" == "Darwin" ]]; then
    arch="mac"
  fi

  local url="${OCP_MIRROR_BASE}/${version}/openshift-install-${arch}.tar.gz"
  info "URL: ${url}"

  if ! curl -sL --fail "$url" | tar xzf - -C "$bin_dir" openshift-install; then
    err "Failed to download openshift-install ${version}"
    err "Check that the version exists: ${OCP_MIRROR_BASE}/${version}/"
    rm -rf "$bin_dir"
    return 1
  fi

  chmod +x "$bin_path"
  local downloaded_version
  downloaded_version=$("$bin_path" version 2>/dev/null | head -1 || echo "unknown")
  info "Downloaded: ${downloaded_version}"

  OPENSHIFT_INSTALL="$bin_path"
}

list_cached_versions() {
  if [[ -d "$OCP_BIN_CACHE" ]]; then
    for d in "${OCP_BIN_CACHE}"/*/; do
      [[ -x "${d}openshift-install" ]] || continue
      local ver
      ver=$(basename "$d")
      local size
      size=$(du -sh "${d}openshift-install" 2>/dev/null | awk '{print $1}')
      printf "  %-20s %s\n" "$ver" "(${size})"
    done
  fi
}

select_ocp_version() {
  if [[ -n "${OCP_VERSION:-}" ]]; then
    info "Using OCP version from config: ${OCP_VERSION}"
  else
    echo ""
    echo -e "${BOLD}Cached openshift-install versions:${NC}"
    local cached
    cached=$(list_cached_versions)
    if [[ -n "$cached" ]]; then
      echo "$cached"
    else
      echo "  (none)"
    fi
    echo ""
    echo "  Enter a version (e.g. 4.17.0) or channel (e.g. stable-4.17, latest-4.18)"
    prompt_value OCP_VERSION "OCP version" "stable-4.17"
  fi

  # Resolve channel names to concrete versions
  OCP_VERSION=$(resolve_ocp_version "$OCP_VERSION")

  # Download or use cached binary
  ensure_openshift_install "$OCP_VERSION"
}

select_profile() {
  echo ""
  echo -e "${BOLD}Available cluster profiles:${NC}"
  list_profiles
  echo ""

  if [[ -n "${CLUSTER_PROFILE:-}" ]]; then
    info "Using profile from config: ${CLUSTER_PROFILE}"
  else
    prompt_value CLUSTER_PROFILE "Select a profile" "default"
  fi

  local profile_file="${CLUSTER_PROFILES_DIR}/${CLUSTER_PROFILE}.yaml"
  if [[ ! -f "$profile_file" ]]; then
    err "Profile not found: ${profile_file}"
    return 1
  fi

  # Read OCP version from profile if set, then prompt/resolve
  local profile_version
  profile_version=$(grep '^# ocp_version:' "$profile_file" | sed 's/^# ocp_version: //' || echo "")
  if [[ -n "$profile_version" && -z "${OCP_VERSION:-}" ]]; then
    OCP_VERSION="$profile_version"
    info "Using OCP version from profile: ${OCP_VERSION}"
  fi

  select_ocp_version
}

generate_install_config() {
  local cluster_name=$1
  local cluster_dir=$2
  local profile_file="${CLUSTER_PROFILES_DIR}/${CLUSTER_PROFILE}.yaml"

  mkdir -p "${cluster_dir}"

  info "Generating install-config.yaml from profile '${CLUSTER_PROFILE}'..."

  local base_domain region worker_type worker_replicas
  base_domain="${BASE_DOMAIN_OVERRIDE:-}"
  region="${AWS_REGION_OVERRIDE:-}"
  worker_type=$(grep 'type:' "$profile_file" | grep -v '^#' | head -1 | awk '{print $2}' || echo "")
  worker_replicas=$(grep 'replicas:' "$profile_file" | grep -v '^#' | head -1 | awk '{print $2}' || echo "3")

  if [[ -z "$base_domain" ]]; then
    prompt_value base_domain "Base domain (e.g. sandbox1234.opentlc.com)"
  fi

  if [[ -z "$region" ]]; then
    prompt_value region "AWS region" "us-east-2"
  fi

  local pull_secret
  pull_secret=$(cat "${PULL_SECRET_FILE}")

  local ssh_key
  if [[ -n "${SSH_PUBLIC_KEY_FILE:-}" && -f "${SSH_PUBLIC_KEY_FILE}" ]]; then
    ssh_key=$(cat "${SSH_PUBLIC_KEY_FILE}")
  elif [[ -f "${HOME}/.ssh/id_rsa.pub" ]]; then
    ssh_key=$(cat "${HOME}/.ssh/id_rsa.pub")
  elif [[ -f "${HOME}/.ssh/id_ed25519.pub" ]]; then
    ssh_key=$(cat "${HOME}/.ssh/id_ed25519.pub")
  else
    prompt_file SSH_PUBLIC_KEY_FILE "Path to SSH public key"
    ssh_key=$(cat "${SSH_PUBLIC_KEY_FILE}")
  fi

  local worker_platform="{}"
  if [[ -n "$worker_type" ]]; then
    worker_platform="
    aws:
      type: ${worker_type}"
  fi

  cat > "${cluster_dir}/install-config.yaml" <<EOF
additionalTrustBundlePolicy: Proxyonly
apiVersion: v1
baseDomain: ${base_domain}
compute:
- architecture: amd64
  hyperthreading: Enabled
  name: worker
  platform: ${worker_platform}
  replicas: ${worker_replicas}
controlPlane:
  architecture: amd64
  hyperthreading: Enabled
  name: master
  platform: {}
  replicas: 3
metadata:
  name: ${cluster_name}
networking:
  clusterNetwork:
  - cidr: 10.128.0.0/14
    hostPrefix: 23
  machineNetwork:
  - cidr: 10.0.0.0/16
  networkType: OVNKubernetes
  serviceNetwork:
  - 172.30.0.0/16
platform:
  aws:
    region: ${region}
    vpc: {}
publish: External
pullSecret: '${pull_secret}'
sshKey: |
  ${ssh_key}
EOF

  info "Written: ${cluster_dir}/install-config.yaml"

  echo ""
  echo -e "${BOLD}Cluster configuration:${NC}"
  echo "  Name:           ${cluster_name}"
  echo "  OCP version:    ${OCP_VERSION:-unknown}"
  echo "  Base domain:    ${base_domain}"
  echo "  AWS region:     ${region}"
  echo "  Worker type:    ${worker_type:-default}"
  echo "  Worker count:   ${worker_replicas}"
  echo "  Install dir:    ${cluster_dir}"
}

run_openshift_install() {
  local cluster_dir=$1
  local installer="${OPENSHIFT_INSTALL:-openshift-install}"

  if [[ ! -x "$installer" ]] && ! command -v "$installer" &>/dev/null; then
    err "openshift-install not found: ${installer}"
    err "Run 'deploy.sh cluster create' to auto-download, or set OCP_VERSION in config.env"
    return 1
  fi

  info "Using: $("$installer" version 2>/dev/null | head -1)"
  info "Starting cluster install (this takes 30-45 minutes)..."
  echo ""

  "$installer" create cluster --dir="${cluster_dir}" --log-level=info

  info "Cluster install complete!"
  echo ""
  echo "  Kubeconfig:  ${cluster_dir}/auth/kubeconfig"
  echo "  Password:    ${cluster_dir}/auth/kubeadmin-password"
  echo ""
  echo -e "${YELLOW}${BOLD}Run this in your shell to use the new cluster:${NC}"
  echo ""
  echo "  export KUBECONFIG=${cluster_dir}/auth/kubeconfig"
  echo ""

  export KUBECONFIG="${cluster_dir}/auth/kubeconfig"
  info "KUBECONFIG set for this script session"
}

run_post_install() {
  local acm_channel="${ACM_CHANNEL:-release-2.16}"
  local gitops_channel="${GITOPS_CHANNEL:-latest}"

  banner "Post-Install: GitOps + ACM"

  info "Installing OpenShift GitOps (channel: ${gitops_channel})..."
  oc apply -f - <<EOF
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: openshift-gitops-operator
  namespace: openshift-operators
spec:
  channel: ${gitops_channel}
  name: openshift-gitops-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
  installPlanApproval: Automatic
EOF

  wait_for_csv openshift-operators openshift-gitops-operator 600
  wait_for_crd argocds.argoproj.io

  info "Installing Advanced Cluster Management (channel: ${acm_channel})..."
  oc apply -f - <<EOF
apiVersion: v1
kind: Namespace
metadata:
  name: open-cluster-management
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: open-cluster-management
  namespace: open-cluster-management
spec:
  targetNamespaces:
    - open-cluster-management
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: advanced-cluster-management
  namespace: open-cluster-management
spec:
  channel: ${acm_channel}
  name: advanced-cluster-management
  source: redhat-operators
  sourceNamespace: openshift-marketplace
  installPlanApproval: Automatic
EOF

  wait_for_csv open-cluster-management advanced-cluster-management 900
  wait_for_crd multiclusterhubs.operator.open-cluster-management.io

  info "Creating MultiClusterHub..."
  oc apply -f - <<EOF
apiVersion: operator.open-cluster-management.io/v1
kind: MultiClusterHub
metadata:
  name: multiclusterhub
  namespace: open-cluster-management
spec: {}
EOF

  info "Waiting for MultiClusterHub to reach Running (10-15 min)..."
  oc -n open-cluster-management wait --for=jsonpath='{.status.phase}'=Running \
    multiclusterhub/multiclusterhub --timeout=1800s

  info "Post-install complete!"
  oc -n open-cluster-management get multiclusterhub multiclusterhub
}

wait_for_csv() {
  local ns="$1" prefix="$2" timeout="${3:-600}"
  info "Waiting for CSV ${prefix}* in ${ns} (timeout ${timeout}s)..."
  local deadline=$(( $(date +%s) + timeout ))
  while (( $(date +%s) < deadline )); do
    local csv phase
    csv=$(oc -n "$ns" get csv -o name 2>/dev/null | grep "/${prefix}" | head -1 || true)
    if [[ -n "$csv" ]]; then
      phase=$(oc -n "$ns" get "$csv" -o jsonpath='{.status.phase}' 2>/dev/null || true)
      echo "  ${csv##*/} -> ${phase:-<none>}"
      [[ "$phase" == "Succeeded" ]] && return 0
    fi
    sleep 10
  done
  err "Timed out waiting for ${prefix} CSV in ${ns}"
  return 1
}

wait_for_crd() {
  local crd="$1" timeout="${2:-300}"
  info "Waiting for CRD ${crd} (timeout ${timeout}s)..."
  oc wait --for=condition=Established "crd/${crd}" --timeout="${timeout}s"
}

bootstrap_argo() {
  local bootstrap_dir="${REPO_ROOT}/bootstrap"

  info "Bootstrapping Argo CD (AppProject, RBAC, root app)..."

  if [[ -d "$bootstrap_dir" ]]; then
    if [[ -f "${bootstrap_dir}/kustomization.yaml" ]]; then
      oc apply -k "$bootstrap_dir"
    else
      for f in "${bootstrap_dir}"/*.yaml; do
        [[ -f "$f" ]] || continue
        oc apply -f "$f"
      done
    fi
    info "Bootstrap applied"
  else
    warn "No bootstrap directory found at ${bootstrap_dir}"
  fi
}

destroy_cluster() {
  local cluster_dir=$1

  if [[ ! -d "$cluster_dir" ]]; then
    err "Cluster directory not found: ${cluster_dir}"
    return 1
  fi

  if [[ ! -f "${cluster_dir}/metadata.json" ]]; then
    err "No metadata.json in ${cluster_dir} — was the cluster installed here?"
    return 1
  fi

  local cluster_name
  cluster_name=$(python3 -c "import json; print(json.load(open('${cluster_dir}/metadata.json'))['clusterName'])" 2>/dev/null || echo "unknown")

  echo ""
  echo -e "${RED}${BOLD}WARNING: This will destroy cluster '${cluster_name}' and all AWS resources.${NC}"
  echo "  Install dir: ${cluster_dir}"
  echo ""

  if confirm "Are you sure you want to destroy this cluster?"; then
    local installer="${OPENSHIFT_INSTALL:-openshift-install}"
    # Try to match the version used to create the cluster
    local install_version
    install_version=$(python3 -c "
import json
m = json.load(open('${cluster_dir}/metadata.json'))
v = m.get('infraID','').split('-')
print(m.get('clusterPlatformMetadata',{}).get('openshift',{}).get('version',''))" 2>/dev/null || echo "")
    if [[ -n "$install_version" && -x "${OCP_BIN_CACHE}/${install_version}/openshift-install" ]]; then
      installer="${OCP_BIN_CACHE}/${install_version}/openshift-install"
      info "Using version-matched installer: ${install_version}"
    fi

    info "Running openshift-install destroy cluster..."
    "$installer" destroy cluster --dir="${cluster_dir}" --log-level=info
    info "Cluster destroyed."

    if confirm "Clean up install artifacts in ${cluster_dir}?"; then
      rm -rf "${cluster_dir}/auth"
      rm -rf "${cluster_dir}/.clusterapi_output"
      rm -f "${cluster_dir}/metadata.json"
      rm -f "${cluster_dir}"/.openshift*
      rm -f "${cluster_dir}"/terraform*
      rm -rf "${cluster_dir}/tls"
      info "Artifacts cleaned up."
    fi
  fi
}
