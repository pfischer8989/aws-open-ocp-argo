#!/usr/bin/env bash
set -euo pipefail

# Fixes the *.apps.<cluster>.<baseDomain> DNS wildcard record for KubeVirt
# HCP clusters with baseDomainPassthrough.
#
# The HyperShift DNS operator creates this record pointing to the private-router
# LB (which only handles API/OAuth/ignition/konnectivity). App traffic (console,
# monitoring, user routes) must go through the management cluster's default
# ingress router, which has the subdomain wildcard passthrough route.
#
# Run AFTER the HostedCluster is created so the base domain can be read from
# the CR, but it can also be run before the cluster finishes installing.

CLUSTER_NS="${2:-clusters}"

# If no cluster name given, fix DNS for both HCP-OSP clusters
if [[ $# -eq 0 ]]; then
  echo "==> Fixing DNS for both HCP-OSP clusters..."
  "$0" hcp-osp-1
  echo ""
  "$0" hcp-osp-2
  exit 0
fi

CLUSTER_NAME="$1"

echo "==> Fixing apps wildcard DNS for HostedCluster ${CLUSTER_NS}/${CLUSTER_NAME}"

# Get the hosted cluster's base domain
BASE_DOMAIN=$(oc get hostedcluster "${CLUSTER_NAME}" -n "${CLUSTER_NS}" \
  -o jsonpath='{.spec.dns.baseDomain}')
APPS_WILDCARD_QUERY="\\052.apps.${CLUSTER_NAME}.${BASE_DOMAIN}"
APPS_WILDCARD="*.apps.${CLUSTER_NAME}.${BASE_DOMAIN}"
echo "    Wildcard record: ${APPS_WILDCARD}"

# Get the management cluster's default ingress LB
MGMT_INGRESS_LB=$(oc get svc router-default -n openshift-ingress \
  -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
if [[ -z "${MGMT_INGRESS_LB}" ]]; then
  echo "ERROR: Could not find management cluster ingress LB"
  exit 1
fi
echo "    Management ingress LB: ${MGMT_INGRESS_LB}"

# Look up the ELB hosted zone ID from the LB itself
REGION=$(echo "${MGMT_INGRESS_LB}" | grep -oP '[a-z]+-[a-z]+-[0-9]+(?=\.elb)')
ELB_ZONE_ID=$(aws elb describe-load-balancers --region "${REGION}" --query \
  "LoadBalancerDescriptions[?DNSName=='${MGMT_INGRESS_LB}'].CanonicalHostedZoneNameID" \
  --output text 2>/dev/null)
if [[ -z "${ELB_ZONE_ID}" || "${ELB_ZONE_ID}" == "None" ]]; then
  ELB_ZONE_ID=$(aws elbv2 describe-load-balancers --region "${REGION}" --query \
    "LoadBalancers[?DNSName=='${MGMT_INGRESS_LB}'].CanonicalHostedZoneId" \
    --output text 2>/dev/null)
fi
if [[ -z "${ELB_ZONE_ID}" || "${ELB_ZONE_ID}" == "None" ]]; then
  echo "ERROR: Could not determine ELB hosted zone ID for ${MGMT_INGRESS_LB}"
  exit 1
fi
echo "    ELB hosted zone: ${ELB_ZONE_ID}"

# Find all Route53 zones for the base domain (both public and private)
ZONE_IDS=$(aws route53 list-hosted-zones --query \
  "HostedZones[?Name=='${BASE_DOMAIN}.'].Id" --output text | sed 's|/hostedzone/||g')
if [[ -z "${ZONE_IDS}" ]]; then
  echo "ERROR: No Route53 hosted zones found for ${BASE_DOMAIN}"
  exit 1
fi

# Also check the parent domain for zones that contain HCP records
PARENT_DOMAIN=$(echo "${BASE_DOMAIN}" | cut -d. -f2-)
PARENT_ZONE_IDS=$(aws route53 list-hosted-zones --query \
  "HostedZones[?Name=='${PARENT_DOMAIN}.'].Id" --output text | sed 's|/hostedzone/||g')

ALL_ZONE_IDS="${ZONE_IDS} ${PARENT_ZONE_IDS}"

CHANGED=0
for ZONE_ID in ${ALL_ZONE_IDS}; do
  ZONE_TYPE=$(aws route53 get-hosted-zone --id "${ZONE_ID}" \
    --query 'HostedZone.Config.PrivateZone' --output text)
  ZONE_NAME=$(aws route53 get-hosted-zone --id "${ZONE_ID}" \
    --query 'HostedZone.Name' --output text)
  if [[ "${ZONE_TYPE}" == "True" ]]; then
    LABEL="private"
  else
    LABEL="public"
  fi

  # Check if this zone has the wildcard record
  CURRENT_TARGET=$(aws route53 list-resource-record-sets --hosted-zone-id "${ZONE_ID}" \
    --query "ResourceRecordSets[?Name=='${APPS_WILDCARD_QUERY}.'].AliasTarget.DNSName" \
    --output text 2>/dev/null | sed 's/\.$//')

  if [[ -z "${CURRENT_TARGET}" || "${CURRENT_TARGET}" == "None" ]]; then
    echo "    Zone ${ZONE_ID} (${LABEL} ${ZONE_NAME}): creating -> ${MGMT_INGRESS_LB}"
  elif [[ "${CURRENT_TARGET}" == "${MGMT_INGRESS_LB}" ]]; then
    echo "    Zone ${ZONE_ID} (${LABEL} ${ZONE_NAME}): already correct"
    continue
  else
    echo "    Zone ${ZONE_ID} (${LABEL} ${ZONE_NAME}): ${CURRENT_TARGET} -> ${MGMT_INGRESS_LB}"
  fi
  aws route53 change-resource-record-sets --hosted-zone-id "${ZONE_ID}" --change-batch "{
    \"Changes\": [{
      \"Action\": \"UPSERT\",
      \"ResourceRecordSet\": {
        \"Name\": \"${APPS_WILDCARD}\",
        \"Type\": \"A\",
        \"AliasTarget\": {
          \"HostedZoneId\": \"${ELB_ZONE_ID}\",
          \"DNSName\": \"${MGMT_INGRESS_LB}\",
          \"EvaluateTargetHealth\": false
        }
      }
    }]
  }" --query 'ChangeInfo.{Id:Id,Status:Status}' --output table
  CHANGED=$((CHANGED + 1))
done

if [[ ${CHANGED} -eq 0 ]]; then
  echo "==> All zones already correct, nothing changed."
else
  echo ""
  echo "==> Updated ${CHANGED} zone(s). The hosted cluster's console and routes"
  echo "    should become reachable within 1-2 minutes."
fi
