#!/usr/bin/env bash
set -euo pipefail

# Creates the AWS resources needed for the Loki S3 backend:
#   1. S3 bucket
#   2. IAM policy (least-privilege for Loki)
#   3. IAM user with access key
#   4. Generates manifests/loki-s3-secret.yaml (gitignored)
#
# Prerequisites: aws CLI configured with permissions to create
# S3 buckets, IAM users, and IAM policies.
#
# Usage:
#   ./setup-s3.sh                          # defaults: region from AWS config, auto-generated bucket name
#   ./setup-s3.sh -r us-east-2             # explicit region
#   ./setup-s3.sh -b my-bucket-name        # explicit bucket name
#   ./setup-s3.sh -r us-east-2 -b my-bucket

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SECRET_FILE="${SCRIPT_DIR}/manifests/loki-s3-secret.yaml"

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
BUCKET="${BUCKET:-netobserv-loki-$(aws sts get-caller-identity --query Account --output text)-${REGION}}"
IAM_USER="netobserv-loki-s3"
POLICY_NAME="netobserv-loki-s3"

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
  name: loki-s3
  namespace: netobserv
stringData:
  bucketnames: "${BUCKET}"
  endpoint: "https://s3.${REGION}.amazonaws.com"
  access_key_id: "${ACCESS_KEY_ID}"
  access_key_secret: "${SECRET_ACCESS_KEY}"
  region: "${REGION}"
EOF

echo ""
echo "Done. Resources created:"
echo "  S3 bucket:    ${BUCKET}"
echo "  IAM user:     ${IAM_USER}"
echo "  IAM policy:   ${POLICY_NAME}"
echo "  Secret file:  ${SECRET_FILE}"
echo ""
echo "Next steps:"
echo "  oc create namespace netobserv 2>/dev/null || true"
echo "  oc apply -f ${SECRET_FILE}"
echo "  oc apply -f ${SCRIPT_DIR}/application.yaml"
