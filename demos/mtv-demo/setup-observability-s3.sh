#!/usr/bin/env bash
set -euo pipefail

# Creates the AWS resources needed for ACM Observability (Thanos) S3 backend:
#   1. S3 bucket
#   2. IAM policy (least-privilege for Thanos)
#   3. IAM user with access key
#   4. Generates and applies the thanos-object-storage secret
#
# Prerequisites: aws CLI, oc CLI (logged in), jq
#
# Usage:
#   export KUBECONFIG=/path/to/kubeconfig
#   ./setup-observability-s3.sh                    # defaults
#   ./setup-observability-s3.sh -r us-west-2       # explicit region
#   ./setup-observability-s3.sh -b my-bucket-name  # explicit bucket name

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SECRET_FILE="${SCRIPT_DIR}/manifests/observability/thanos-object-storage-secret.yaml"

REGION=""
BUCKET=""

while getopts "r:b:" opt; do
  case ${opt} in
    r) REGION="${OPTARG}" ;;
    b) BUCKET="${OPTARG}" ;;
    *) echo "Usage: $0 [-r region] [-b bucket-name]" >&2; exit 1 ;;
  esac
done

REGION="${REGION:-$(aws configure get region 2>/dev/null || echo "us-east-1")}"
BUCKET="${BUCKET:-acm-observability-$(aws sts get-caller-identity --query Account --output text)-${REGION}}"
IAM_USER="acm-observability-s3"
POLICY_NAME="acm-observability-s3"

echo "Region:    ${REGION}"
echo "Bucket:    ${BUCKET}"
echo "IAM user:  ${IAM_USER}"
echo ""

# --- S3 bucket ---
if aws s3api head-bucket --bucket "${BUCKET}" 2>/dev/null; then
  echo "Bucket ${BUCKET} already exists, skipping."
else
  echo "Creating S3 bucket ${BUCKET}..."
  if [[ "${REGION}" == "us-east-1" ]]; then
    aws s3api create-bucket --bucket "${BUCKET}" --region "${REGION}"
  else
    aws s3api create-bucket --bucket "${BUCKET}" --region "${REGION}" \
      --create-bucket-configuration LocationConstraint="${REGION}"
  fi
fi

# --- IAM policy ---
POLICY_DOC=$(cat <<POLICY
{
  "Version": "2012-10-17",
  "Statement": [
    {
      "Effect": "Allow",
      "Action": [
        "s3:PutObject",
        "s3:GetObject",
        "s3:DeleteObject",
        "s3:ListBucket",
        "s3:GetBucketLocation"
      ],
      "Resource": [
        "arn:aws:s3:::${BUCKET}",
        "arn:aws:s3:::${BUCKET}/*"
      ]
    }
  ]
}
POLICY
)

ACCOUNT_ID=$(aws sts get-caller-identity --query Account --output text)
POLICY_ARN="arn:aws:iam::${ACCOUNT_ID}:policy/${POLICY_NAME}"

if aws iam get-policy --policy-arn "${POLICY_ARN}" &>/dev/null; then
  echo "IAM policy ${POLICY_NAME} already exists, skipping."
else
  echo "Creating IAM policy ${POLICY_NAME}..."
  aws iam create-policy --policy-name "${POLICY_NAME}" \
    --policy-document "${POLICY_DOC}" --output text --query 'Policy.Arn'
fi

# --- IAM user ---
if aws iam get-user --user-name "${IAM_USER}" &>/dev/null; then
  echo "IAM user ${IAM_USER} already exists, skipping."
else
  echo "Creating IAM user ${IAM_USER}..."
  aws iam create-user --user-name "${IAM_USER}"
fi

echo "Attaching policy to user..."
aws iam attach-user-policy --user-name "${IAM_USER}" --policy-arn "${POLICY_ARN}"

# --- Access key ---
echo "Creating access key..."
KEY_JSON=$(aws iam create-access-key --user-name "${IAM_USER}" --output json)
ACCESS_KEY_ID=$(echo "${KEY_JSON}" | jq -r '.AccessKey.AccessKeyId')
SECRET_ACCESS_KEY=$(echo "${KEY_JSON}" | jq -r '.AccessKey.SecretAccessKey')

# --- Generate secret YAML ---
cat > "${SECRET_FILE}" <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: thanos-object-storage
  namespace: open-cluster-management-observability
type: Opaque
stringData:
  thanos.yaml: |
    type: s3
    config:
      bucket: ${BUCKET}
      endpoint: s3.${REGION}.amazonaws.com
      insecure: false
      access_key: ${ACCESS_KEY_ID}
      secret_key: ${SECRET_ACCESS_KEY}
EOF

echo ""
echo "Done. Resources created:"
echo "  S3 bucket:    ${BUCKET}"
echo "  IAM user:     ${IAM_USER}"
echo "  IAM policy:   ${POLICY_NAME}"
echo "  Secret file:  ${SECRET_FILE}"
echo ""
echo "Next steps:"
echo "  1. Create the observability namespace:"
echo "     oc create namespace open-cluster-management-observability"
echo "  2. Apply the secret (must exist before Argo syncs the MCO CR):"
echo "     oc apply -f ${SECRET_FILE}"
echo "  3. Deploy the demo (if not already deployed):"
echo "     oc apply -f ${SCRIPT_DIR}/application.yaml"
