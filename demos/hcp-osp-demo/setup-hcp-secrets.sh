#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MANIFESTS_DIR="${SCRIPT_DIR}/manifests"
CLUSTERS=("hcp-osp-1" "hcp-osp-2")

usage() {
    cat <<EOF
Usage: $(basename "$0") <pull-secret-file>

Creates the Kubernetes Secret manifests needed by both HCP-OSP clusters:
  1. Pull secrets   (from your Red Hat pull secret JSON file)
  2. etcd encryption keys (randomly generated, unique per cluster)

Arguments:
  pull-secret-file   Path to your OpenShift pull secret JSON file
                     (download from https://console.redhat.com/openshift/install/pull-secret)

Generated files (gitignored, never commit):
  ${MANIFESTS_DIR}/hcp-osp-1/pull-secret.yaml
  ${MANIFESTS_DIR}/hcp-osp-1/etcd-encryption-secret.yaml
  ${MANIFESTS_DIR}/hcp-osp-2/pull-secret.yaml
  ${MANIFESTS_DIR}/hcp-osp-2/etcd-encryption-secret.yaml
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

PULL_SECRET_B64=$(base64 -w0 < "${PULL_SECRET_FILE}")

for CLUSTER in "${CLUSTERS[@]}"; do
    CLUSTER_DIR="${MANIFESTS_DIR}/${CLUSTER}"

    echo ""
    echo "==> Generating secrets for ${CLUSTER}..."

    echo "    Generating pull-secret.yaml..."
    cat > "${CLUSTER_DIR}/pull-secret.yaml" <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: ${CLUSTER}-pull-secret
  namespace: clusters
  annotations:
    argocd.argoproj.io/sync-wave: "0"
type: kubernetes.io/dockerconfigjson
data:
  .dockerconfigjson: ${PULL_SECRET_B64}
EOF
    echo "    Written: ${CLUSTER_DIR}/pull-secret.yaml"

    echo "    Generating etcd-encryption-secret.yaml..."
    ETCD_KEY_B64=$(openssl rand 32 | base64 -w0)
    cat > "${CLUSTER_DIR}/etcd-encryption-secret.yaml" <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: ${CLUSTER}-etcd-encryption-key
  namespace: clusters
  annotations:
    argocd.argoproj.io/sync-wave: "0"
type: Opaque
data:
  key: ${ETCD_KEY_B64}
EOF
    echo "    Written: ${CLUSTER_DIR}/etcd-encryption-secret.yaml"
done

echo ""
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
    for CLUSTER in "${CLUSTERS[@]}"; do
        HC_FILE="${MANIFESTS_DIR}/${CLUSTER}/hostedcluster.yaml"
        sed -i "s/REPLACE_WITH_BASE_DOMAIN/${BASE_DOMAIN}/" "${HC_FILE}"
        sed -i "s/REPLACE_WITH_APPS_DOMAIN/${APPS_DOMAIN}/" "${HC_FILE}"
        echo "    Updated:  ${HC_FILE}"
    done
fi

echo ""
echo "==> Setup complete."
echo ""
echo "Next steps:"
echo "  1. Apply the secrets to the cluster:"
echo "       oc create namespace clusters --dry-run=client -o yaml | oc apply -f -"
for CLUSTER in "${CLUSTERS[@]}"; do
    echo "       oc apply -f ${MANIFESTS_DIR}/${CLUSTER}/pull-secret.yaml"
    echo "       oc apply -f ${MANIFESTS_DIR}/${CLUSTER}/etcd-encryption-secret.yaml"
done
echo "  2. Enable nested virtualization (if on AWS):  ./virt-enable.sh"
echo "  3. Enable wildcard ingress on the hub cluster:"
echo "       oc patch ingresscontroller -n openshift-ingress-operator default \\"
echo "         --type=json -p '[{\"op\":\"add\",\"path\":\"/spec/routeAdmission\",\"value\":{\"wildcardPolicy\":\"WildcardsAllowed\"}}]'"
echo "  4. Deploy the demo:  oc apply -f application.yaml"
echo "  5. Once HCP clusters are ready, provision EDPM nodes:  ./setup-edpm-nodes.sh"
echo "  6. Deploy OSP into HCP clusters:  ./deploy-osp.sh"
