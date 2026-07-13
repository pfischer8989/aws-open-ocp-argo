#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MANIFESTS_DIR="${SCRIPT_DIR}/manifests/hcp"

usage() {
    cat <<EOF
Usage: $(basename "$0") <pull-secret-file>

Creates the Kubernetes Secret manifests needed by the HCP demo:
  1. Pull secret   (from your Red Hat pull secret JSON file)
  2. etcd encryption key (randomly generated)

Arguments:
  pull-secret-file   Path to your OpenShift pull secret JSON file
                     (download from https://console.redhat.com/openshift/install/pull-secret)

The generated files are written to:
  ${MANIFESTS_DIR}/pull-secret.yaml
  ${MANIFESTS_DIR}/etcd-encryption-secret.yaml

These files are gitignored and must NOT be committed.
EOF
    exit 1
}

if [[ $# -ne 1 ]]; then
    usage
fi

PULL_SECRET_FILE="$1"

if [[ ! -f "${PULL_SECRET_FILE}" ]]; then
    echo "ERROR: Pull secret file not found: ${PULL_SECRET_FILE}"
    exit 1
fi

echo "==> Validating pull secret JSON..."
if ! python3 -c "import json, sys; json.load(open(sys.argv[1]))" "${PULL_SECRET_FILE}" 2>/dev/null; then
    echo "ERROR: ${PULL_SECRET_FILE} is not valid JSON"
    exit 1
fi

echo "==> Generating pull-secret.yaml..."
PULL_SECRET_B64=$(base64 -w0 < "${PULL_SECRET_FILE}")

cat > "${MANIFESTS_DIR}/pull-secret.yaml" <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: hcp-demo-pull-secret
  namespace: clusters
  annotations:
    argocd.argoproj.io/sync-wave: "0"
type: kubernetes.io/dockerconfigjson
data:
  .dockerconfigjson: ${PULL_SECRET_B64}
EOF

echo "    Written: ${MANIFESTS_DIR}/pull-secret.yaml"

echo "==> Generating etcd-encryption-secret.yaml..."
ETCD_KEY=$(openssl rand -base64 32)
ETCD_KEY_B64=$(echo -n "${ETCD_KEY}" | base64 -w0)

cat > "${MANIFESTS_DIR}/etcd-encryption-secret.yaml" <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: hcp-demo-etcd-encryption-key
  namespace: clusters
  annotations:
    argocd.argoproj.io/sync-wave: "0"
type: Opaque
data:
  key: ${ETCD_KEY_B64}
EOF

echo "    Written: ${MANIFESTS_DIR}/etcd-encryption-secret.yaml"

echo "==> Detecting hub cluster domains..."
BASE_DOMAIN=$(oc get dns cluster -o jsonpath='{.spec.baseDomain}' 2>/dev/null || true)
APPS_DOMAIN=$(oc get ingresses.config.openshift.io cluster -o jsonpath='{.spec.domain}' 2>/dev/null || true)
if [[ -z "${BASE_DOMAIN}" || -z "${APPS_DOMAIN}" ]]; then
    echo "WARNING: Could not detect cluster domains. Update hostedcluster.yaml manually:"
    echo "         Replace REPLACE_WITH_BASE_DOMAIN with your cluster's base domain."
    echo "         Replace REPLACE_WITH_APPS_DOMAIN with your cluster's apps domain."
else
    echo "    Base domain: ${BASE_DOMAIN}"
    echo "    Apps domain: ${APPS_DOMAIN}"
    sed -i "s/REPLACE_WITH_BASE_DOMAIN/${BASE_DOMAIN}/" "${MANIFESTS_DIR}/hostedcluster.yaml"
    sed -i "s/REPLACE_WITH_APPS_DOMAIN/${APPS_DOMAIN}/" "${MANIFESTS_DIR}/hostedcluster.yaml"
    echo "    Updated:  ${MANIFESTS_DIR}/hostedcluster.yaml"
fi

echo ""
echo "==> Setup complete."
echo ""
echo "Next steps:"
echo "  1. Apply the secrets to the cluster (creates the namespace if needed):"
echo "       oc create namespace clusters --dry-run=client -o yaml | oc apply -f -"
echo "       oc apply -f ${MANIFESTS_DIR}/pull-secret.yaml"
echo "       oc apply -f ${MANIFESTS_DIR}/etcd-encryption-secret.yaml"
echo "  2. Enable nested virtualization (if on AWS):  ./virt-enable.sh"
echo "  3. Enable wildcard ingress on the hub cluster:"
echo "       oc patch ingresscontroller -n openshift-ingress-operator default \\"
echo "         --type=json -p '[{\"op\":\"add\",\"path\":\"/spec/routeAdmission\",\"value\":{\"wildcardPolicy\":\"WildcardsAllowed\"}}]'"
echo "  4. Deploy the demo:  oc apply -f application.yaml"
