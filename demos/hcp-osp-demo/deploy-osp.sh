#!/usr/bin/env bash
set -euo pipefail

# Deploys RHOSO 18 into both HCP clusters:
#   1. Extracts guest cluster kubeconfigs from the hub
#   2. Installs MetalLB and openstack-operator
#   3. Creates OSP secrets
#   4. Applies MetalLB config, NetConfig, NADs
#   5. Deploys OpenStackControlPlane and DataPlaneNodeSet
#
# Prerequisites:
#   - Hub cluster KUBECONFIG set
#   - Both HCP clusters available (oc get hostedcluster -n clusters)
#   - EDPM nodes provisioned (./setup-edpm-nodes.sh)
#   - SSH key at ~/.ssh/hcp-osp-edpm-key.pem
#
# Usage:
#   export KUBECONFIG=/path/to/hub-kubeconfig
#   ./deploy-osp.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OSP_MANIFESTS="${SCRIPT_DIR}/osp-manifests"
CLUSTERS=("hcp-osp-1" "hcp-osp-2")
SSH_KEY_FILE="${SSH_KEY_FILE:-$HOME/.ssh/hcp-osp-edpm-key.pem}"
RHSM_ACTIVATION_KEY="${RHSM_ACTIVATION_KEY:-69a2538f-49d7-4f40-8377-bc794a4b16ab}"
RHSM_ORG_ID="${RHSM_ORG_ID:-11009103}"
KUBECONFIG_DIR="/tmp/hcp-osp-kubeconfigs"

mkdir -p "$KUBECONFIG_DIR"

wait_for_csv() {
  local kubeconfig="$1" ns="$2" prefix="$3" timeout="${4:-600}"
  echo "  Waiting for CSV ${prefix}* in ${ns} (timeout ${timeout}s)..."
  local deadline=$(( $(date +%s) + timeout ))
  while (( $(date +%s) < deadline )); do
    local csv phase
    csv=$(oc --kubeconfig="$kubeconfig" -n "$ns" get csv -o name 2>/dev/null | grep "/${prefix}" | head -1 || true)
    if [[ -n "$csv" ]]; then
      phase=$(oc --kubeconfig="$kubeconfig" -n "$ns" get "$csv" -o jsonpath='{.status.phase}' 2>/dev/null || true)
      echo "    ${csv##*/} -> ${phase:-<none>}"
      [[ "$phase" == "Succeeded" ]] && return 0
    fi
    sleep 15
  done
  echo "  ERROR: Timed out waiting for ${prefix} CSV in ${ns}" >&2
  return 1
}

wait_for_crd() {
  local kubeconfig="$1" crd="$2" timeout="${3:-300}"
  echo "  Waiting for CRD ${crd} (timeout ${timeout}s)..."
  oc --kubeconfig="$kubeconfig" wait --for=condition=Established "crd/${crd}" --timeout="${timeout}s"
}

echo "=== HCP-OSP Demo: Deploy RHOSO 18 ==="
echo ""

# --- Validate prerequisites ---
if [[ ! -f "$SSH_KEY_FILE" ]]; then
  echo "ERROR: SSH key not found at $SSH_KEY_FILE"
  echo "       Run ./setup-edpm-nodes.sh first."
  exit 1
fi

for CLUSTER in "${CLUSTERS[@]}"; do
  echo "--- Checking HCP cluster: $CLUSTER ---"

  # Check HostedCluster is available
  HC_AVAILABLE=$(oc get hostedcluster "$CLUSTER" -n clusters -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null || echo "False")
  if [[ "$HC_AVAILABLE" != "True" ]]; then
    echo "ERROR: HostedCluster $CLUSTER is not Available (status: $HC_AVAILABLE)"
    echo "       Wait for the HCP cluster to be fully ready."
    exit 1
  fi
  echo "  HostedCluster is Available."

  # Extract guest kubeconfig
  GUEST_KC="${KUBECONFIG_DIR}/${CLUSTER}.kubeconfig"
  oc get secret "${CLUSTER}-admin-kubeconfig" -n clusters \
    -o jsonpath='{.data.kubeconfig}' | base64 -d > "$GUEST_KC"
  echo "  Kubeconfig extracted to: $GUEST_KC"

  # Verify guest cluster access
  NODE_COUNT=$(oc --kubeconfig="$GUEST_KC" get nodes --no-headers 2>/dev/null | wc -l)
  echo "  Guest cluster nodes: $NODE_COUNT"
  echo ""
done

# --- Deploy to each HCP cluster ---
for CLUSTER in "${CLUSTERS[@]}"; do
  GUEST_KC="${KUBECONFIG_DIR}/${CLUSTER}.kubeconfig"
  OVERLAY="${OSP_MANIFESTS}/overlays/${CLUSTER}"

  echo "=========================================="
  echo "  Deploying RHOSO 18 to $CLUSTER"
  echo "=========================================="
  echo ""

  # Stage 1: Install operators (cert-manager + MetalLB + openstack-operator)
  echo "Stage 1: Installing operators..."
  oc --kubeconfig="$GUEST_KC" apply -k "${OSP_MANIFESTS}/base/cert-manager/"
  oc --kubeconfig="$GUEST_KC" apply -k "${OSP_MANIFESTS}/base/metallb/"
  oc --kubeconfig="$GUEST_KC" apply -k "${OSP_MANIFESTS}/base/openstack-operator/"
  oc --kubeconfig="$GUEST_KC" apply -f "${OSP_MANIFESTS}/base/openstack-namespace.yaml"
  echo ""

  # Stage 2: Wait for operator CRDs
  echo "Stage 2: Waiting for operator CRDs..."
  wait_for_csv "$GUEST_KC" "cert-manager-operator" "cert-manager-operator" 600
  wait_for_csv "$GUEST_KC" "metallb-system" "metallb-operator" 600
  wait_for_crd "$GUEST_KC" "metallbs.metallb.io" 300
  echo "  Applying MetalLB CR..."
  oc --kubeconfig="$GUEST_KC" apply -f "${OSP_MANIFESTS}/base/metallb/metallb.yaml"

  wait_for_csv "$GUEST_KC" "openstack-operators" "openstack-operator" 900
  wait_for_crd "$GUEST_KC" "openstacks.operator.openstack.org" 300

  echo "  Creating OpenStack CR to trigger sub-operator installation..."
  # Disable openstack-baremetal: it requires the BareMetalHost CRD (metal3.io)
  # which doesn't exist on HCP guest clusters (no BMO). Not needed for EDPM.
  oc --kubeconfig="$GUEST_KC" apply -f - <<'OSCR'
apiVersion: operator.openstack.org/v1beta1
kind: OpenStack
metadata:
  name: openstack
  namespace: openstack-operators
spec:
  operatorOverrides:
    - name: openstack-baremetal
      replicas: 0
OSCR

  echo "  Waiting for sub-operator CRDs..."
  wait_for_crd "$GUEST_KC" "openstackcontrolplanes.core.openstack.org" 600
  wait_for_crd "$GUEST_KC" "openstackdataplanenodesets.dataplane.openstack.org" 600
  echo ""

  # Stage 3: Create OSP secrets
  echo "Stage 3: Creating OSP secrets..."

  # Generate random passwords/keys for the osp-secret
  OSP_PASSWORD=$(openssl rand -hex 16)
  BARBICAN_KEK=$(openssl rand -base64 32)
  DB_ROOT_PASSWORD=$(openssl rand -hex 16)
  oc --kubeconfig="$GUEST_KC" -n openstack create secret generic osp-secret \
    --from-literal=AdminPassword="$OSP_PASSWORD" \
    --from-literal=DatabasePassword="$OSP_PASSWORD" \
    --from-literal=DbRootPassword="$DB_ROOT_PASSWORD" \
    --from-literal=CinderPassword="$OSP_PASSWORD" \
    --from-literal=GlancePassword="$OSP_PASSWORD" \
    --from-literal=NeutronPassword="$OSP_PASSWORD" \
    --from-literal=NovaPassword="$OSP_PASSWORD" \
    --from-literal=PlacementPassword="$OSP_PASSWORD" \
    --from-literal=HeatPassword="$OSP_PASSWORD" \
    --from-literal=HeatAuthEncryptionKey="$OSP_PASSWORD" \
    --from-literal=BarbicanPassword="$OSP_PASSWORD" \
    --from-literal=BarbicanSimpleCryptoKEK="$BARBICAN_KEK" \
    --from-literal=MetadataSecret="$OSP_PASSWORD" \
    --dry-run=client -o yaml | oc --kubeconfig="$GUEST_KC" apply -f -

  # Create SSH key secret for EDPM ansible
  oc --kubeconfig="$GUEST_KC" -n openstack create secret generic dataplane-ansible-ssh-private-key \
    --from-file=ssh-privatekey="$SSH_KEY_FILE" \
    --dry-run=client -o yaml | oc --kubeconfig="$GUEST_KC" apply -f -

  # Create subscription-manager secret for EDPM RHSM registration
  oc --kubeconfig="$GUEST_KC" -n openstack create secret generic subscription-manager \
    --from-literal=rhsm_activation_key="${RHSM_ACTIVATION_KEY}" \
    --from-literal=rhsm_org_id="${RHSM_ORG_ID}" \
    --dry-run=client -o yaml | oc --kubeconfig="$GUEST_KC" apply -f -
  echo ""

  # Stage 4: Apply MetalLB config + NetConfig + NADs via overlay
  echo "Stage 4: Applying network configuration..."

  # Apply overlay, substituting RHSM placeholders in the DataPlaneNodeSet
  oc kustomize "$OVERLAY" | \
    sed "s/REPLACE_RHSM_ACTIVATION_KEY/${RHSM_ACTIVATION_KEY}/g; s/REPLACE_RHSM_ORG_ID/${RHSM_ORG_ID}/g" | \
    oc --kubeconfig="$GUEST_KC" apply -f -
  echo ""

  # Stage 5: Wait for control plane to be ready
  echo "Stage 5: Waiting for OpenStackControlPlane..."
  echo "  This may take 10-20 minutes."
  echo "  Monitor with: oc --kubeconfig=$GUEST_KC -n openstack get openstackcontrolplane"

  deadline=$(( $(date +%s) + 1200 ))
  while (( $(date +%s) < deadline )); do
    cp_ready=$(oc --kubeconfig="$GUEST_KC" -n openstack get openstackcontrolplane controlplane \
      -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "False")
    if [[ "$cp_ready" == "True" ]]; then
      echo "  Control plane is ready!"
      break
    fi
    echo "  Not ready yet, waiting..."
    sleep 30
  done
  echo ""

  # Stage 6: Create ovncontroller-config ConfigMap
  # The operator skips this when nicMappings is empty (which is required for KubeVirt VMs)
  echo "Stage 6: Creating ovncontroller-config ConfigMap..."

  # Get the OVN SB DB connection address
  # With networkAttachment: ctlplane, the SB DB should have a LoadBalancer VIP
  sb_svc=$(oc --kubeconfig="$GUEST_KC" -n openstack get svc -l service=ovsdbserver-sb \
    -o name 2>/dev/null | head -1 || true)

  if [[ -n "$sb_svc" ]]; then
    sb_ip=$(oc --kubeconfig="$GUEST_KC" -n openstack get "$sb_svc" \
      -o jsonpath='{.status.loadBalancer.ingress[0].ip}' 2>/dev/null || true)
  fi

  if [[ -z "$sb_ip" ]]; then
    # Fallback: try to find the SB DB pod IP on ctlplane network
    sb_ip=$(oc --kubeconfig="$GUEST_KC" -n openstack get pods -l service=ovsdbserver-sb \
      -o jsonpath='{.items[0].metadata.annotations.k8s\.v1\.cni\.cncf\.io/network-status}' 2>/dev/null \
      | jq -r '.[] | select(.name | contains("ctlplane")) | .ips[0]' 2>/dev/null || true)
  fi

  if [[ -z "$sb_ip" ]]; then
    echo "  WARNING: Could not determine OVN SB DB IP. You may need to create ovncontroller-config manually."
    echo "  Check: oc --kubeconfig=$GUEST_KC -n openstack get svc -l service=ovsdbserver-sb"
  else
    echo "  OVN SB DB IP: $sb_ip"

    # Get the OVN container image from the openstack-operator CSV
    ovn_image=$(oc --kubeconfig="$GUEST_KC" -n openstack-operators get csv -o json 2>/dev/null \
      | jq -r '.items[].spec.relatedImages[]? | select(.name | contains("ovn-controller")) | .image' 2>/dev/null \
      | head -1 || true)

    if [[ -z "$ovn_image" ]]; then
      ovn_image="registry.redhat.io/rhosp-rhel9/openstack-ovn-controller:18.0"
    fi

    oc --kubeconfig="$GUEST_KC" -n openstack apply -f - <<CMEOF
apiVersion: v1
kind: ConfigMap
metadata:
  name: ovncontroller-config
  namespace: openstack
data:
  ovsdb-config: ""
  ovn-encap-type: geneve
  ovn-bridge: br-int
  ovn-bridge-mappings: "datacentre:br-tenant"
  ovn-cms-options: ""
  enable-chassis-as-gw: "false"
  ovnControllerImage: "${ovn_image}"
  ovnControllerOvsImage: "${ovn_image}"
  OVNSbConnection: "tcp:${sb_ip}:6642"
CMEOF
    echo "  Created ovncontroller-config ConfigMap"
  fi
  echo ""

  echo "--- $CLUSTER deployment complete ---"
  echo ""
done

echo "=========================================="
echo "  Deployment Summary"
echo "=========================================="
echo ""
echo "  Both RHOSO 18 instances have been initiated."
echo ""
echo "  Monitor progress:"
for CLUSTER in "${CLUSTERS[@]}"; do
  GUEST_KC="${KUBECONFIG_DIR}/${CLUSTER}.kubeconfig"
  echo ""
  echo "  $CLUSTER:"
  echo "    oc --kubeconfig=$GUEST_KC get openstackcontrolplane -n openstack"
  echo "    oc --kubeconfig=$GUEST_KC get openstackdataplanenodeset -n openstack"
  echo "    oc --kubeconfig=$GUEST_KC get pods -n openstack"
done
echo ""
echo "  Once the control planes are ready, create a DataPlaneDeployment"
echo "  to configure the EDPM compute nodes:"
echo ""
for CLUSTER in "${CLUSTERS[@]}"; do
  GUEST_KC="${KUBECONFIG_DIR}/${CLUSTER}.kubeconfig"
  echo "    oc --kubeconfig=$GUEST_KC -n openstack create -f - <<EOF"
  echo "    apiVersion: dataplane.openstack.org/v1beta1"
  echo "    kind: OpenStackDataPlaneDeployment"
  echo "    metadata:"
  echo "      name: edpm-deployment"
  echo "    spec:"
  echo "      nodeSets:"
  echo "        - edpm-compute"
  echo "    EOF"
  echo ""
done
