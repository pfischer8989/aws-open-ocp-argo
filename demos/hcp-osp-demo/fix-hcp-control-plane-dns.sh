#!/usr/bin/env bash
set -euo pipefail

# Creates Route53 records for HCP control plane routes (ignition, API,
# konnectivity, oauth) pointing to each cluster's private-router ELB.
#
# The default ingress controller has a routeSelector that EXCLUDES routes
# labeled hypershift.openshift.io/hosted-control-plane, so traffic for these
# routes must go to the private-router LB instead. Without these records the
# *.apps wildcard sends traffic to the default ingress, which rejects the
# routes and presents the wrong TLS cert — VMs fail ignition with x509 errors.
#
# Run AFTER HostedClusters are created. Safe to re-run (uses UPSERT).

CLUSTER_NS="${2:-clusters}"

if [[ $# -eq 0 ]]; then
  echo "==> Fixing control-plane DNS for both HCP-OSP clusters..."
  "$0" hcp-osp-1
  echo ""
  "$0" hcp-osp-2
  exit 0
fi

CLUSTER_NAME="$1"
HCP_NS="clusters-${CLUSTER_NAME}"

echo "==> Fixing control-plane route DNS for HostedCluster ${CLUSTER_NS}/${CLUSTER_NAME}"

# Get the private-router LB hostname
PRIVATE_ROUTER_LB=$(oc get svc router -n "${HCP_NS}" \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}' 2>/dev/null)
if [[ -z "${PRIVATE_ROUTER_LB}" ]]; then
  echo "ERROR: No private-router LB found in namespace ${HCP_NS}"
  exit 1
fi
echo "    Private-router LB: ${PRIVATE_ROUTER_LB}"

# Look up the ELB hosted zone ID
REGION=$(echo "${PRIVATE_ROUTER_LB}" | grep -oP '[a-z]+-[a-z]+-[0-9]+(?=\.elb)')
ELB_ZONE_ID=$(aws elb describe-load-balancers --region "${REGION}" --query \
  "LoadBalancerDescriptions[?DNSName=='${PRIVATE_ROUTER_LB}'].CanonicalHostedZoneNameID" \
  --output text 2>/dev/null)
if [[ -z "${ELB_ZONE_ID}" || "${ELB_ZONE_ID}" == "None" ]]; then
  ELB_ZONE_ID=$(aws elbv2 describe-load-balancers --region "${REGION}" --query \
    "LoadBalancers[?DNSName=='${PRIVATE_ROUTER_LB}'].CanonicalHostedZoneId" \
    --output text 2>/dev/null)
fi
if [[ -z "${ELB_ZONE_ID}" || "${ELB_ZONE_ID}" == "None" ]]; then
  echo "ERROR: Could not determine ELB hosted zone ID for ${PRIVATE_ROUTER_LB}"
  exit 1
fi
echo "    ELB hosted zone: ${ELB_ZONE_ID}"

# Collect control-plane route hostnames (those with the hosted-control-plane label)
ROUTE_HOSTS=$(oc get routes -n "${HCP_NS}" \
  -l 'hypershift.openshift.io/hosted-control-plane' \
  -o jsonpath='{range .items[*]}{.spec.host}{"\n"}{end}' | \
  grep -v '\.hypershift\.local$')
if [[ -z "${ROUTE_HOSTS}" ]]; then
  echo "ERROR: No control-plane routes found in ${HCP_NS}"
  exit 1
fi
echo "    Routes:"
while IFS= read -r h; do echo "      ${h}"; done <<< "${ROUTE_HOSTS}"

# Determine base domain from the first route hostname
FIRST_HOST=$(head -1 <<< "${ROUTE_HOSTS}")
BASE_DOMAIN=$(echo "${FIRST_HOST}" | sed 's/^[^.]*\.//')

# Find all Route53 zones that could hold these records
ZONE_IDS=""
SEARCH_DOMAIN="${BASE_DOMAIN}"
while [[ "${SEARCH_DOMAIN}" == *.* ]]; do
  IDS=$(aws route53 list-hosted-zones --query \
    "HostedZones[?Name=='${SEARCH_DOMAIN}.'].Id" --output text 2>/dev/null | \
    sed 's|/hostedzone/||g')
  ZONE_IDS="${ZONE_IDS} ${IDS}"
  SEARCH_DOMAIN=$(echo "${SEARCH_DOMAIN}" | cut -d. -f2-)
done
ZONE_IDS=$(echo "${ZONE_IDS}" | xargs)
if [[ -z "${ZONE_IDS}" ]]; then
  echo "ERROR: No Route53 hosted zones found for ${BASE_DOMAIN}"
  exit 1
fi

CHANGED=0
for ZONE_ID in ${ZONE_IDS}; do
  ZONE_TYPE=$(aws route53 get-hosted-zone --id "${ZONE_ID}" \
    --query 'HostedZone.Config.PrivateZone' --output text)
  ZONE_NAME=$(aws route53 get-hosted-zone --id "${ZONE_ID}" \
    --query 'HostedZone.Name' --output text)
  LABEL="public"
  [[ "${ZONE_TYPE}" == "True" ]] && LABEL="private"

  # Build a batch of UPSERT changes for all route hostnames
  CHANGES=""
  ZONE_CHANGED=0
  while IFS= read -r HOST; do
    [[ -z "${HOST}" ]] && continue

    CURRENT_TARGET=$(aws route53 list-resource-record-sets --hosted-zone-id "${ZONE_ID}" \
      --query "ResourceRecordSets[?Name=='${HOST}.'].AliasTarget.DNSName" \
      --output text 2>/dev/null | sed 's/\.$//')

    if [[ "${CURRENT_TARGET}" == "${PRIVATE_ROUTER_LB}" ]]; then
      continue
    fi

    [[ -n "${CHANGES}" ]] && CHANGES+=","
    CHANGES+="{
      \"Action\": \"UPSERT\",
      \"ResourceRecordSet\": {
        \"Name\": \"${HOST}\",
        \"Type\": \"A\",
        \"AliasTarget\": {
          \"HostedZoneId\": \"${ELB_ZONE_ID}\",
          \"DNSName\": \"${PRIVATE_ROUTER_LB}\",
          \"EvaluateTargetHealth\": false
        }
      }
    }"
    ZONE_CHANGED=1
  done <<< "${ROUTE_HOSTS}"

  if [[ ${ZONE_CHANGED} -eq 0 ]]; then
    echo "    Zone ${ZONE_ID} (${LABEL} ${ZONE_NAME}): already correct"
    continue
  fi

  echo "    Zone ${ZONE_ID} (${LABEL} ${ZONE_NAME}): updating -> ${PRIVATE_ROUTER_LB}"
  aws route53 change-resource-record-sets --hosted-zone-id "${ZONE_ID}" \
    --change-batch "{\"Changes\": [${CHANGES}]}" \
    --query 'ChangeInfo.{Id:Id,Status:Status}' --output table
  CHANGED=$((CHANGED + 1))
done

if [[ ${CHANGED} -eq 0 ]]; then
  echo "==> All zones already correct, nothing changed."
else
  echo ""
  echo "==> Updated ${CHANGED} zone(s). VMs should be able to reach ignition"
  echo "    and API server within 1-2 minutes."
fi
