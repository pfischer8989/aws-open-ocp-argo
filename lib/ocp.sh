#!/usr/bin/env bash
# Shared OpenShift operations — secrets, ingress, DNS fixes.

generate_pull_secret_manifest() {
  local pull_secret_file=$1
  local output_file=$2
  local secret_name=$3
  local namespace=${4:-clusters}

  info "Validating pull secret JSON..."
  if ! python3 -c "import json, sys; json.load(open(sys.argv[1]))" "${pull_secret_file}" 2>/dev/null; then
    err "${pull_secret_file} is not valid JSON"
    return 1
  fi

  local b64
  b64=$(base64 -w0 < "${pull_secret_file}")

  cat > "${output_file}" <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: ${secret_name}
  namespace: ${namespace}
  annotations:
    argocd.argoproj.io/sync-wave: "0"
type: kubernetes.io/dockerconfigjson
data:
  .dockerconfigjson: ${b64}
EOF

  info "Written: ${output_file}"
}

generate_etcd_secret_manifest() {
  local output_file=$1
  local secret_name=$2
  local namespace=${3:-clusters}

  local key_b64
  key_b64=$(openssl rand 32 | base64 -w0)

  cat > "${output_file}" <<EOF
apiVersion: v1
kind: Secret
metadata:
  name: ${secret_name}
  namespace: ${namespace}
  annotations:
    argocd.argoproj.io/sync-wave: "0"
type: Opaque
data:
  key: ${key_b64}
EOF

  info "Written: ${output_file}"
}

patch_hostedcluster_domains() {
  local manifest_file=$1
  local base_domain=$2
  local apps_domain=$3

  local current_base
  current_base=$(grep 'baseDomain:' "$manifest_file" | head -1 | awk '{print $2}' || echo "")

  if [[ "$current_base" == "$base_domain" ]]; then
    info "Domains already correct in ${manifest_file}"
    return 0
  fi

  if [[ "$current_base" == "REPLACE_WITH_BASE_DOMAIN" || -z "$current_base" ]]; then
    sed -i "s/REPLACE_WITH_BASE_DOMAIN/${base_domain}/" "${manifest_file}"
    sed -i "s/REPLACE_WITH_APPS_DOMAIN/${apps_domain}/" "${manifest_file}"
  else
    warn "Updating domain: ${current_base} -> ${base_domain}"
    local old_apps="apps.${current_base}"
    sed -i "s|${current_base}|${base_domain}|g" "${manifest_file}"
    local new_apps_hostname="api-hcp-demo.apps.${apps_domain}"
    # Fix the API hostname which uses the apps domain, not base domain
    sed -i "s|hostname: api-hcp-demo\.apps\..*|hostname: api-hcp-demo.${apps_domain}|" "${manifest_file}"
  fi
  info "Patched domains in ${manifest_file}"
}

enable_wildcard_ingress() {
  local current
  current=$(oc get ingresscontroller default -n openshift-ingress-operator \
    -o jsonpath='{.spec.routeAdmission.wildcardPolicy}' 2>/dev/null || echo "")

  if [[ "$current" == "WildcardsAllowed" ]]; then
    info "Wildcard ingress already enabled"
    return 0
  fi

  info "Enabling wildcard ingress on default IngressController..."
  oc patch ingresscontroller -n openshift-ingress-operator default \
    --type=json -p '[{"op":"add","path":"/spec/routeAdmission","value":{"wildcardPolicy":"WildcardsAllowed"}}]'
  info "Wildcard ingress enabled"
}

apply_secrets_out_of_band() {
  local namespace=$1; shift

  oc create namespace "${namespace}" --dry-run=client -o yaml | oc apply -f -
  for secret_file in "$@"; do
    if [[ -f "$secret_file" ]]; then
      oc apply -f "$secret_file"
      info "Applied: ${secret_file}"
    else
      err "Secret file not found: ${secret_file}"
      return 1
    fi
  done
}

fix_apps_dns() {
  local cluster_name=$1
  local cluster_ns=${2:-clusters}

  info "Fixing apps wildcard DNS for HostedCluster ${cluster_ns}/${cluster_name}"

  local hc_base_domain
  hc_base_domain=$(oc get hostedcluster "${cluster_name}" -n "${cluster_ns}" \
    -o jsonpath='{.spec.dns.baseDomain}')
  local apps_wildcard="\\052.apps.${cluster_name}.${hc_base_domain}"
  info "Wildcard record: *.apps.${cluster_name}.${hc_base_domain}"

  local mgmt_ingress_lb
  mgmt_ingress_lb=$(oc get svc router-default -n openshift-ingress \
    -o jsonpath='{.status.loadBalancer.ingress[0].hostname}')
  if [[ -z "${mgmt_ingress_lb}" ]]; then
    err "Could not find management cluster ingress LB"
    return 1
  fi
  info "Management ingress LB: ${mgmt_ingress_lb}"

  local region
  region=$(echo "${mgmt_ingress_lb}" | grep -oP '[a-z]+-[a-z]+-[0-9]+(?=\.elb)')
  local elb_zone_id
  elb_zone_id=$(aws elb describe-load-balancers --region "${region}" --query \
    "LoadBalancerDescriptions[?DNSName=='${mgmt_ingress_lb}'].CanonicalHostedZoneNameID" \
    --output text 2>/dev/null)
  if [[ -z "${elb_zone_id}" || "${elb_zone_id}" == "None" ]]; then
    elb_zone_id=$(aws elbv2 describe-load-balancers --region "${region}" --query \
      "LoadBalancers[?DNSName=='${mgmt_ingress_lb}'].CanonicalHostedZoneId" \
      --output text 2>/dev/null)
  fi
  if [[ -z "${elb_zone_id}" || "${elb_zone_id}" == "None" ]]; then
    err "Could not determine ELB hosted zone ID for ${mgmt_ingress_lb}"
    return 1
  fi
  info "ELB hosted zone: ${elb_zone_id}"

  local zone_ids
  zone_ids=$(aws route53 list-hosted-zones --query \
    "HostedZones[?Name=='${hc_base_domain}.'].Id" --output text | sed 's|/hostedzone/||g')

  local parent_domain
  parent_domain=$(echo "${hc_base_domain}" | cut -d. -f2-)
  local parent_zone_ids
  parent_zone_ids=$(aws route53 list-hosted-zones --query \
    "HostedZones[?Name=='${parent_domain}.'].Id" --output text | sed 's|/hostedzone/||g')

  local all_zone_ids="${zone_ids} ${parent_zone_ids}"
  local changed=0

  for zone_id in ${all_zone_ids}; do
    local zone_type zone_name label
    zone_type=$(aws route53 get-hosted-zone --id "${zone_id}" \
      --query 'HostedZone.Config.PrivateZone' --output text)
    zone_name=$(aws route53 get-hosted-zone --id "${zone_id}" \
      --query 'HostedZone.Name' --output text)
    if [[ "${zone_type}" == "True" ]]; then label="private"; else label="public"; fi

    local current_target
    current_target=$(aws route53 list-resource-record-sets --hosted-zone-id "${zone_id}" \
      --query "ResourceRecordSets[?Name=='${apps_wildcard}.'].AliasTarget.DNSName" \
      --output text 2>/dev/null | sed 's/\.$//')

    if [[ -z "${current_target}" || "${current_target}" == "None" ]]; then
      continue
    fi

    if [[ "${current_target}" == "${mgmt_ingress_lb}" ]]; then
      info "Zone ${zone_id} (${label} ${zone_name}): already correct"
      continue
    fi

    info "Zone ${zone_id} (${label} ${zone_name}): ${current_target} -> ${mgmt_ingress_lb}"
    aws route53 change-resource-record-sets --hosted-zone-id "${zone_id}" --change-batch "{
      \"Changes\": [{
        \"Action\": \"UPSERT\",
        \"ResourceRecordSet\": {
          \"Name\": \"${apps_wildcard}\",
          \"Type\": \"A\",
          \"AliasTarget\": {
            \"HostedZoneId\": \"${elb_zone_id}\",
            \"DNSName\": \"${mgmt_ingress_lb}\",
            \"EvaluateTargetHealth\": false
          }
        }
      }]
    }" --query 'ChangeInfo.{Id:Id,Status:Status}' --output table
    changed=$((changed + 1))
  done

  if [[ ${changed} -eq 0 ]]; then
    info "All zones already correct, nothing changed."
  else
    info "Updated ${changed} zone(s). Routes should become reachable within 1-2 minutes."
  fi
}
