#!/usr/bin/env bash
set -euo pipefail

# Cluster-side prerequisites for the UDN demo.
#
# Run once after the cluster is up and OpenShift GitOps is installed.
# Requires: oc CLI (logged in as cluster-admin)
#
# What this does:
#   1. Patches the CNO to enable FRR, RouteAdvertisements, Local Gateway
#      mode, and global IP forwarding (required for VRF-Lite)
#   2. Installs kubernetes-nmstate operator (if not already installed)
#   3. Verifies frr-k8s daemonset is running
#
# Usage:
#   export KUBECONFIG=/path/to/kubeconfig
#   ./setup-cluster.sh

echo "=== UDN Demo: Cluster Prerequisites ==="
echo ""

# --- Step 1: CNO patch ---
echo "1. Patching cluster network operator for FRR + RouteAdvertisements + Local Gateway..."

CURRENT_ROUTING=$(oc get network.operator cluster -o jsonpath='{.spec.defaultNetwork.ovnKubernetesConfig.gatewayConfig.routingViaHost}' 2>/dev/null || echo "")
CURRENT_IPFWD=$(oc get network.operator cluster -o jsonpath='{.spec.defaultNetwork.ovnKubernetesConfig.gatewayConfig.ipForwarding}' 2>/dev/null || echo "")
CURRENT_RA=$(oc get network.operator cluster -o jsonpath='{.spec.defaultNetwork.ovnKubernetesConfig.routeAdvertisements}' 2>/dev/null || echo "")
CURRENT_FRR=$(oc get network.operator cluster -o jsonpath='{.spec.additionalRoutingCapabilities.providers}' 2>/dev/null || echo "")

if [[ "$CURRENT_ROUTING" == "true" && "$CURRENT_IPFWD" == "Global" && "$CURRENT_RA" == "Enabled" && "$CURRENT_FRR" == *"FRR"* ]]; then
  echo "   CNO already configured correctly, skipping patch."
else
  oc patch network.operator.openshift.io cluster --type=merge -p '{
    "spec": {
      "additionalRoutingCapabilities": { "providers": ["FRR"] },
      "defaultNetwork": { "ovnKubernetesConfig": {
        "routeAdvertisements": "Enabled",
        "gatewayConfig": { "routingViaHost": true, "ipForwarding": "Global" }
      }}
    }
  }'
  echo "   CNO patched. This may trigger a rolling restart of ovnkube pods."
  echo "   Waiting for cluster network operator to stabilize..."
  sleep 10
  oc wait co network --for=condition=Progressing=False --timeout=300s 2>/dev/null || true
  oc wait co network --for=condition=Available=True --timeout=300s
  echo "   CNO stable."
fi
echo ""

# --- Step 2: Install kubernetes-nmstate operator ---
echo "2. Installing kubernetes-nmstate operator..."
if oc get csv -n openshift-nmstate 2>/dev/null | grep -qi succeeded; then
  echo "   kubernetes-nmstate operator already installed and Succeeded."
else
  echo "   Creating namespace and operator subscription..."

  oc apply -f - <<'EOF'
apiVersion: v1
kind: Namespace
metadata:
  name: openshift-nmstate
  labels:
    pod-security.kubernetes.io/audit: privileged
    pod-security.kubernetes.io/enforce: privileged
    pod-security.kubernetes.io/warn: privileged
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: openshift-nmstate
  namespace: openshift-nmstate
spec:
  targetNamespaces:
    - openshift-nmstate
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: kubernetes-nmstate-operator
  namespace: openshift-nmstate
spec:
  channel: stable
  name: kubernetes-nmstate-operator
  source: redhat-operators
  sourceNamespace: openshift-marketplace
  installPlanApproval: Automatic
EOF

  echo "   Waiting for operator CSV to reach Succeeded..."
  for i in $(seq 1 30); do
    if oc get csv -n openshift-nmstate 2>/dev/null | grep -qi succeeded; then
      break
    fi
    sleep 10
  done

  if oc get csv -n openshift-nmstate 2>/dev/null | grep -qi succeeded; then
    echo "   kubernetes-nmstate operator: OK (Succeeded)"
  else
    echo "   WARNING: operator CSV not yet Succeeded after 5 minutes."
    echo "   Check: oc get csv -n openshift-nmstate"
    echo "   The NMState NNCPs (blue/red) will fail until this is ready."
  fi

  # Wait for the NMState CRD to be registered before creating the CR
  echo "   Waiting for NMState CRD to be available..."
  for i in $(seq 1 30); do
    if oc get crd nmstates.nmstate.io &>/dev/null; then
      break
    fi
    sleep 5
  done

  if ! oc get crd nmstates.nmstate.io &>/dev/null; then
    echo "   WARNING: NMState CRD not found after 150s. Check operator logs."
    echo "   Skipping NMState CR creation."
  else
    echo "   Creating NMState CR..."
    oc apply -f - <<'EOF'
apiVersion: nmstate.io/v1
kind: NMState
metadata:
  name: nmstate
EOF
  fi

  echo "   Waiting for nmstate handler pods..."
  sleep 5
  oc -n openshift-nmstate wait --for=condition=Ready pod -l component=kubernetes-nmstate-handler --timeout=120s 2>/dev/null || true

  if oc -n openshift-nmstate get pods --no-headers 2>/dev/null | grep -q Running; then
    echo "   NMState handler: Running"
  else
    echo "   WARNING: NMState handler pods not yet running."
    echo "   Check: oc -n openshift-nmstate get pods"
  fi
fi
echo ""

# --- Step 3: Verify frr-k8s ---
echo "3. Checking frr-k8s daemonset..."
FRR_PODS=$(oc -n openshift-frr-k8s get pods --no-headers 2>/dev/null | grep -c Running || echo "0")
if [[ "$FRR_PODS" -ge 1 ]]; then
  echo "   frr-k8s daemonset: OK ($FRR_PODS running pod(s))"
else
  echo "   WARNING: frr-k8s daemonset has no running pods."
  echo "   The CNO patch above should create it. Wait a few minutes and re-check:"
  echo "     oc -n openshift-frr-k8s get pods"
fi
echo ""

# --- Step 4: Show node info for NNCP configuration ---
echo "4. OCP node hostnames (needed for NNCP nodeSelector and FRRConfiguration):"
oc get nodes -o custom-columns=NAME:.metadata.name,STATUS:.status.conditions[-1:].type --no-headers
echo ""
echo "   Update the following manifests with the correct hostname:"
echo "     - manifests/blue/nncp.yaml"
echo "     - manifests/blue/frrconfiguration.yaml"
echo "     - manifests/red/nncp.yaml"
echo "     - manifests/red/frrconfiguration.yaml"
echo ""

echo "=== Cluster prerequisites complete ==="
echo ""
echo "Next steps:"
echo "  1. Run ./setup-aws.sh to create the FRR EC2 instance and ENIs"
echo "  2. Update the NNCP and FRRConfiguration manifests with node/ENI details"
echo "  3. Deploy: oc apply -f application.yaml"
