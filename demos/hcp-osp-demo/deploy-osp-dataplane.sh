#!/usr/bin/env bash
set -euo pipefail

# Triggers EDPM dataplane deployment on both HCP clusters.
# This runs Ansible against the EDPM compute nodes to configure them
# as Nova compute hosts.
#
# Prerequisites:
#   - Hub cluster KUBECONFIG set
#   - Both HCP clusters available with OpenStackControlPlane ready
#   - deploy-osp.sh completed successfully
#
# Usage:
#   export KUBECONFIG=/path/to/hub-kubeconfig
#   ./deploy-osp-dataplane.sh

CLUSTERS=("hcp-osp-1" "hcp-osp-2")
KUBECONFIG_DIR="/tmp/hcp-osp-kubeconfigs"

mkdir -p "$KUBECONFIG_DIR"

echo "=== HCP-OSP Demo: Deploy EDPM Dataplane ==="
echo ""

for CLUSTER in "${CLUSTERS[@]}"; do
  GUEST_KC="${KUBECONFIG_DIR}/${CLUSTER}.kubeconfig"

  # Extract guest kubeconfig
  oc get secret "${CLUSTER}-admin-kubeconfig" -n clusters \
    -o jsonpath='{.data.kubeconfig}' | base64 -d > "$GUEST_KC"

  # Verify control plane is ready
  CP_STATUS=$(oc --kubeconfig="$GUEST_KC" -n openstack get openstackcontrolplane controlplane -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "False")
  if [[ "$CP_STATUS" != "True" ]]; then
    CP_MSG=$(oc --kubeconfig="$GUEST_KC" -n openstack get openstackcontrolplane controlplane -o jsonpath='{.status.conditions[?(@.type=="Ready")].message}' 2>/dev/null || echo "unknown")
    echo "ERROR: OpenStackControlPlane on $CLUSTER is not ready: $CP_MSG"
    exit 1
  fi

  echo "--- $CLUSTER: Control plane ready, creating DataPlaneDeployment ---"
  oc --kubeconfig="$GUEST_KC" -n openstack apply -f - <<EOF
apiVersion: dataplane.openstack.org/v1beta1
kind: OpenStackDataPlaneDeployment
metadata:
  name: edpm-deployment
spec:
  nodeSets:
    - edpm-compute
EOF
  echo ""
done

echo "=========================================="
echo "  Dataplane deployments initiated"
echo "=========================================="
echo ""
echo "  Ansible is now configuring the EDPM compute nodes."
echo "  This may take 15-30 minutes per cluster."
echo ""
echo "  Monitor progress:"
for CLUSTER in "${CLUSTERS[@]}"; do
  GUEST_KC="${KUBECONFIG_DIR}/${CLUSTER}.kubeconfig"
  echo ""
  echo "  $CLUSTER:"
  echo "    oc --kubeconfig=$GUEST_KC -n openstack get openstackdataplanedeployment"
  echo "    oc --kubeconfig=$GUEST_KC -n openstack get openstackdataplanenodeset"
  echo "    oc --kubeconfig=$GUEST_KC -n openstack logs -f job/edpm-deployment-edpm-compute"
done
echo ""
