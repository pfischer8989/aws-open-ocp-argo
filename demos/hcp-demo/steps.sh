#!/usr/bin/env bash
# hcp-demo step definitions — sourced by deploy.sh

DEMO_NAME="hcp-demo"
DEMO_DESCRIPTION="Hosted Control Planes with KubeVirt Workers and UDN"
DEMO_REQUIRES_VIRT=true
DEMO_RECOMMENDED_PROFILES="virt hcp-osp"
DEMO_DIR="${REPO_ROOT}/demos/hcp-demo"
MANIFESTS_DIR="${DEMO_DIR}/manifests/hcp"

HCP_CLUSTER_NAME="hcp-demo"
HCP_NAMESPACE="${HCP_NAMESPACE:-clusters}"

hcp_demo_preflight() {
  banner "HCP Demo — ${DEMO_DESCRIPTION}"

  check_prereqs oc aws python3 openssl base64 jq
  check_oc_login
  check_aws_auth
  detect_cluster_info

  prompt_file PULL_SECRET_FILE "Path to OpenShift pull secret JSON file"

  echo ""
  info "Configuration:"
  echo "  Pull secret:     ${PULL_SECRET_FILE}"
  echo "  Cluster name:    ${HCP_CLUSTER_NAME}"
  echo "  Namespace:       ${HCP_NAMESPACE}"
  echo "  Base domain:     ${BASE_DOMAIN}"
  echo "  Apps domain:     ${APPS_DOMAIN}"
  echo "  AWS region:      ${AWS_REGION}"
  echo "  Nested virt:     ${NESTED_VIRT:-auto}"

  confirm "Proceed with deployment?" || exit 0
}

hcp_demo_steps() {
  local total=7

  # --- Step 1: Nested virtualization ---
  step_header 1 $total "Enable nested virtualization"
  if [[ "${NESTED_VIRT:-auto}" == "skip" ]]; then
    info "Skipping nested virtualization (NESTED_VIRT=skip)"
  else
    if confirm "Enable nested virtualization on worker nodes? (skip if on bare metal)"; then
      enable_nested_virt "${AWS_REGION}" "${INFRA_NAME}"
    else
      info "Skipping nested virtualization"
    fi
  fi

  # --- Step 2: Wildcard ingress ---
  step_header 2 $total "Enable wildcard ingress"
  enable_wildcard_ingress

  # --- Step 3: Generate secrets ---
  step_header 3 $total "Generate secrets and patch manifests"
  generate_pull_secret_manifest \
    "${PULL_SECRET_FILE}" \
    "${MANIFESTS_DIR}/pull-secret.yaml" \
    "${HCP_CLUSTER_NAME}-pull-secret" \
    "${HCP_NAMESPACE}"

  generate_etcd_secret_manifest \
    "${MANIFESTS_DIR}/etcd-encryption-secret.yaml" \
    "${HCP_CLUSTER_NAME}-etcd-encryption-key" \
    "${HCP_NAMESPACE}"

  patch_hostedcluster_domains \
    "${MANIFESTS_DIR}/hostedcluster.yaml" \
    "${BASE_DOMAIN}" \
    "${APPS_DOMAIN}"

  # --- Step 4: Apply secrets out-of-band ---
  step_header 4 $total "Apply secrets to cluster"
  apply_secrets_out_of_band "${HCP_NAMESPACE}" \
    "${MANIFESTS_DIR}/pull-secret.yaml" \
    "${MANIFESTS_DIR}/etcd-encryption-secret.yaml"

  # --- Step 5: Git commit and push ---
  step_header 5 $total "Commit and push manifest changes"
  if git -C "${REPO_ROOT}" diff --quiet -- "${DEMO_DIR}/manifests/"; then
    info "No manifest changes to commit"
  else
    info "Changed files:"
    git -C "${REPO_ROOT}" diff --name-only -- "${DEMO_DIR}/manifests/"
    if confirm "Commit and push these changes?"; then
      git -C "${REPO_ROOT}" add "${DEMO_DIR}/manifests/"
      git -C "${REPO_ROOT}" commit -m "hcp-demo: update domains for $(echo "${BASE_DOMAIN}" | cut -d. -f1-2)"
      git -C "${REPO_ROOT}" push
      info "Changes pushed"
    else
      warn "Skipping git push — Argo CD will not see the domain changes until you push manually"
    fi
  fi

  # --- Step 6: Deploy Argo CD application ---
  step_header 6 $total "Deploy Argo CD application"
  local app_status
  app_status=$(oc get application "${DEMO_NAME}" -n openshift-gitops -o jsonpath='{.metadata.name}' 2>/dev/null || echo "")
  if [[ -n "$app_status" ]]; then
    info "Argo CD application '${DEMO_NAME}' already exists"
    if confirm "Re-apply the application?"; then
      oc apply -f "${DEMO_DIR}/application.yaml"
    fi
  else
    oc apply -f "${DEMO_DIR}/application.yaml"
    info "Argo CD application created — syncing will take 15-30 minutes"
  fi

  # --- Step 7: Fix apps DNS ---
  step_header 7 $total "Fix apps wildcard DNS"
  info "Waiting for HostedCluster CR to exist before fixing DNS..."
  local dns_ready=false
  for i in $(seq 1 60); do
    if oc get hostedcluster "${HCP_CLUSTER_NAME}" -n "${HCP_NAMESPACE}" &>/dev/null; then
      dns_ready=true
      break
    fi
    echo -n "."
    sleep 10
  done
  echo ""

  if [[ "$dns_ready" == "true" ]]; then
    fix_apps_dns "${HCP_CLUSTER_NAME}" "${HCP_NAMESPACE}"
  else
    warn "HostedCluster CR not found after 10 minutes."
    warn "Run this manually later: ./fix-hcp-dns.sh"
  fi

  banner "HCP Demo deployment complete!"
  echo "  The cluster will take 15-30 minutes to fully provision."
  echo ""
  echo "  Monitor progress:"
  echo "    oc get hostedcluster ${HCP_CLUSTER_NAME} -n ${HCP_NAMESPACE} -w"
  echo ""
  echo "  Once Available, get the kubeconfig:"
  echo "    oc get secret -n ${HCP_NAMESPACE} ${HCP_CLUSTER_NAME}-admin-kubeconfig \\"
  echo "      -o jsonpath='{.data.kubeconfig}' | base64 -d > /tmp/${HCP_CLUSTER_NAME}-kubeconfig"
  echo ""
}

hcp_demo_destroy() {
  banner "Tearing down HCP Demo"

  local app_exists
  app_exists=$(oc get application "${DEMO_NAME}" -n openshift-gitops -o jsonpath='{.metadata.name}' 2>/dev/null || echo "")
  if [[ -z "$app_exists" ]]; then
    info "Argo CD application '${DEMO_NAME}' not found — nothing to tear down"
    return 0
  fi

  echo "This will delete the Argo CD application and all managed resources:"
  echo "  - KubeVirt VMs and NodePool"
  echo "  - HostedCluster"
  echo "  - CNV operator"
  echo "  - UDN"
  echo "  - clusters / clusters-hcp-demo namespaces"

  if confirm "Proceed with teardown?"; then
    oc delete -f "${DEMO_DIR}/application.yaml"
    info "Application deleted. Argo CD is pruning resources."
    info "If HostedCluster gets stuck, remove finalizers:"
    echo "  oc patch hostedcluster ${HCP_CLUSTER_NAME} -n ${HCP_NAMESPACE} --type=json -p '[{\"op\":\"remove\",\"path\":\"/metadata/finalizers\"}]'"
  fi
}

hcp_demo_status() {
  banner "HCP Demo Status"

  echo -e "${BOLD}Argo CD Application:${NC}"
  oc get application "${DEMO_NAME}" -n openshift-gitops 2>/dev/null || echo "  Not deployed"
  echo ""

  echo -e "${BOLD}CNV Operator:${NC}"
  oc get csv -n openshift-cnv 2>/dev/null | grep -i kubevirt || echo "  Not installed"
  echo ""

  echo -e "${BOLD}HyperShift Addon:${NC}"
  oc get managedclusteraddon hypershift-addon -n local-cluster 2>/dev/null || echo "  Not installed"
  echo ""

  echo -e "${BOLD}HostedCluster:${NC}"
  oc get hostedcluster "${HCP_CLUSTER_NAME}" -n "${HCP_NAMESPACE}" 2>/dev/null || echo "  Not created"
  echo ""

  echo -e "${BOLD}NodePool:${NC}"
  oc get nodepool "${HCP_CLUSTER_NAME}" -n "${HCP_NAMESPACE}" 2>/dev/null || echo "  Not created"
  echo ""

  echo -e "${BOLD}VMs:${NC}"
  oc get vm -n "clusters-${HCP_CLUSTER_NAME}" 2>/dev/null || echo "  None"
  echo ""
}
