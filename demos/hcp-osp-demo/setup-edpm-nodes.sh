#!/usr/bin/env bash
set -euo pipefail

# Creates the AWS infrastructure for EDPM compute nodes with per-network subnets:
#   1. Groups hub workers by AZ and assigns AZs to OSP clusters
#   2. Creates 4 subnets per OSP cluster (ctlplane, internalapi, storage, tenant)
#   3. Creates ENIs on hub workers (4 per worker) and EDPM nodes (3 additional)
#   4. Applies NMState NNCPs on hub workers to create bridges
#   5. Launches 4x RHEL 9.4 EC2 instances (2 per OSP cluster)
#
# Prerequisites:
#   - aws CLI configured with credentials
#   - oc CLI logged into the hub cluster
#   - jq installed
#   - NMState operator installed on hub (manifests/operators/nmstate/)
#
# Usage:
#   export KUBECONFIG=/path/to/kubeconfig
#   ./setup-edpm-nodes.sh

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

TAG_KEY="hcp-osp-demo"
TAG_VAL="true"
KEY_NAME="hcp-osp-edpm-key"
KEY_FILE="$HOME/.ssh/${KEY_NAME}.pem"
SG_NAME="hcp-osp-edpm"
EDPM_INSTANCE_TYPE="${EDPM_INSTANCE_TYPE:-m5.xlarge}"

# Network definitions per OSP cluster
# Each cluster gets 4 subnets: ctlplane, internalapi, storage, tenant
declare -A OSP_SUBNETS
OSP_SUBNETS[osp-1-ctlplane]="210"
OSP_SUBNETS[osp-1-internalapi]="211"
OSP_SUBNETS[osp-1-storage]="212"
OSP_SUBNETS[osp-1-tenant]="213"
OSP_SUBNETS[osp-2-ctlplane]="220"
OSP_SUBNETS[osp-2-internalapi]="221"
OSP_SUBNETS[osp-2-storage]="222"
OSP_SUBNETS[osp-2-tenant]="223"

NETWORKS=("ctlplane" "internalapi" "storage" "tenant")
BRIDGE_NAMES=("br-ctlplane" "br-intapi" "br-storage" "br-tenant")

echo "=== HCP-OSP Demo: EDPM Node Infrastructure Setup ==="
echo ""

# --- Auto-discover cluster infrastructure ---
echo "Discovering cluster infrastructure..."

INFRA_NAME=$(oc get infrastructure cluster -o jsonpath='{.status.infrastructureName}')
REGION=$(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.aws.region}')

if [[ -z "$INFRA_NAME" || -z "$REGION" ]]; then
  echo "Error: could not determine cluster infrastructure name or region" >&2
  exit 1
fi

echo "  Cluster:  $INFRA_NAME"
echo "  Region:   $REGION"

VPC_ID=$(aws ec2 describe-vpcs --region "$REGION" \
  --filters "Name=tag:kubernetes.io/cluster/${INFRA_NAME},Values=owned" \
  --query 'Vpcs[0].VpcId' --output text)

if [[ "$VPC_ID" == "None" || -z "$VPC_ID" ]]; then
  echo "Error: could not find VPC for cluster $INFRA_NAME" >&2
  exit 1
fi

VPC_CIDR=$(aws ec2 describe-vpcs --region "$REGION" --vpc-ids "$VPC_ID" \
  --query 'Vpcs[0].CidrBlock' --output text)
VPC_PREFIX=$(echo "$VPC_CIDR" | cut -d. -f1-2)

echo "  VPC:      $VPC_ID ($VPC_CIDR)"

# --- Group workers by AZ ---
echo ""
echo "Grouping workers by availability zone..."

WORKER_INSTANCES=$(aws ec2 describe-instances --region "$REGION" \
  --filters \
    "Name=tag:kubernetes.io/cluster/${INFRA_NAME},Values=owned" \
    "Name=instance-state-name,Values=running" \
  --query 'Reservations[].Instances[?Tags[?Key==`Name` && contains(Value, `worker`)]].{Id:InstanceId,Az:Placement.AvailabilityZone}' \
  --output json | jq -c '.[] | .[]')

declare -A AZ_WORKERS
declare -A AZ_WORKER_COUNT
while IFS= read -r worker; do
  az=$(echo "$worker" | jq -r '.Az')
  id=$(echo "$worker" | jq -r '.Id')
  AZ_WORKERS[$az]+="$id "
  AZ_WORKER_COUNT[$az]=$(( ${AZ_WORKER_COUNT[$az]:-0} + 1 ))
done <<< "$WORKER_INSTANCES"

for az in "${!AZ_WORKERS[@]}"; do
  echo "  $az: ${AZ_WORKER_COUNT[$az]} workers (${AZ_WORKERS[$az]})"
done

# Pick the two AZs with the most workers
SORTED_AZS=($(for az in "${!AZ_WORKER_COUNT[@]}"; do
  echo "${AZ_WORKER_COUNT[$az]} $az"
done | sort -rn | awk '{print $2}'))

OSP1_AZ="${SORTED_AZS[0]}"
OSP2_AZ="${SORTED_AZS[1]}"

read -ra OSP1_WORKER_IDS <<< "${AZ_WORKERS[$OSP1_AZ]}"
read -ra OSP2_WORKER_IDS <<< "${AZ_WORKERS[$OSP2_AZ]}"

echo ""
echo "  osp-1 AZ: $OSP1_AZ (${#OSP1_WORKER_IDS[@]} workers)"
echo "  osp-2 AZ: $OSP2_AZ (${#OSP2_WORKER_IDS[@]} workers)"
echo ""

# Map cluster to AZ and workers
declare -A CLUSTER_AZ CLUSTER_WORKERS
CLUSTER_AZ[osp-1]="$OSP1_AZ"
CLUSTER_AZ[osp-2]="$OSP2_AZ"
CLUSTER_WORKERS[osp-1]="${AZ_WORKERS[$OSP1_AZ]}"
CLUSTER_WORKERS[osp-2]="${AZ_WORKERS[$OSP2_AZ]}"

# --- Helper functions ---
create_subnet() {
  local cidr="$1" az="$2" name="$3"
  local subnet_id

  subnet_id=$(aws ec2 describe-subnets --region "$REGION" \
    --filters "Name=vpc-id,Values=$VPC_ID" "Name=cidr-block,Values=$cidr" \
    --query 'Subnets[0].SubnetId' --output text 2>/dev/null || echo "None")

  if [[ "$subnet_id" == "None" || -z "$subnet_id" ]]; then
    subnet_id=$(aws ec2 create-subnet --region "$REGION" \
      --vpc-id "$VPC_ID" \
      --cidr-block "$cidr" \
      --availability-zone "$az" \
      --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=$name},{Key=$TAG_KEY,Value=$TAG_VAL}]" \
      --query 'Subnet.SubnetId' --output text)
    echo "  Created $name: $subnet_id" >&2
  else
    echo "  Already exists $name: $subnet_id" >&2
  fi
  echo "$subnet_id"
}

create_eni() {
  local subnet_id="$1" private_ip="$2" desc="$3" name="$4" sg_id="$5"
  local eni_id

  eni_id=$(aws ec2 describe-network-interfaces --region "$REGION" \
    --filters "Name=subnet-id,Values=$subnet_id" "Name=private-ip-address,Values=$private_ip" \
    --query 'NetworkInterfaces[0].NetworkInterfaceId' --output text 2>/dev/null || echo "None")

  if [[ "$eni_id" == "None" || -z "$eni_id" ]]; then
    eni_id=$(aws ec2 create-network-interface --region "$REGION" \
      --subnet-id "$subnet_id" \
      --private-ip-address "$private_ip" \
      --description "$desc" \
      --groups "$sg_id" \
      --tag-specifications "ResourceType=network-interface,Tags=[{Key=Name,Value=$name},{Key=$TAG_KEY,Value=$TAG_VAL}]" \
      --query 'NetworkInterface.NetworkInterfaceId' --output text)
    echo "  Created $name: $eni_id" >&2
  else
    echo "  Already exists $name: $eni_id" >&2
  fi

  aws ec2 modify-network-interface-attribute --region "$REGION" \
    --network-interface-id "$eni_id" \
    --no-source-dest-check > /dev/null

  echo "$eni_id"
}

attach_eni() {
  local instance_id="$1" eni_id="$2" device_index="$3"

  current_attach=$(aws ec2 describe-network-interfaces --region "$REGION" \
    --network-interface-ids "$eni_id" \
    --query 'NetworkInterfaces[0].Attachment.InstanceId' --output text 2>/dev/null || echo "None")

  if [[ "$current_attach" == "$instance_id" ]]; then
    echo "    $eni_id already attached to $instance_id"
    return
  elif [[ "$current_attach" != "None" && -n "$current_attach" ]]; then
    echo "    WARNING: $eni_id attached to different instance $current_attach, skipping"
    return
  fi

  aws ec2 attach-network-interface --region "$REGION" \
    --instance-id "$instance_id" \
    --network-interface-id "$eni_id" \
    --device-index "$device_index" > /dev/null
  echo "    Attached $eni_id to $instance_id at device-index $device_index"
}

# --- Create all subnets ---
echo "Creating subnets (4 per OSP cluster, 8 total)..."

declare -A SUBNET_IDS
for cluster in osp-1 osp-2; do
  az="${CLUSTER_AZ[$cluster]}"
  for net in "${NETWORKS[@]}"; do
    third_octet="${OSP_SUBNETS[${cluster}-${net}]}"
    cidr="${VPC_PREFIX}.${third_octet}.0/24"
    name="hcp-${cluster}-${net}"
    SUBNET_IDS[${cluster}-${net}]=$(create_subnet "$cidr" "$az" "$name")
  done
done
echo ""

# --- NAT Gateway routing (ctlplane subnets only) ---
echo "Configuring NAT Gateway routing for ctlplane subnets..."

NAT_GW=$(aws ec2 describe-nat-gateways --region "$REGION" \
  --filter "Name=vpc-id,Values=$VPC_ID" "Name=state,Values=available" \
  --query 'NatGateways[0].NatGatewayId' --output text 2>/dev/null || echo "None")

if [[ "$NAT_GW" == "None" || -z "$NAT_GW" ]]; then
  echo "  WARNING: No NAT Gateway found. EDPM nodes will not have internet access."
else
  echo "  NAT Gateway: $NAT_GW"

  TRANSIT_RT_NAME="hcp-osp-edpm-transit-rt"
  TRANSIT_RT_ID=$(aws ec2 describe-route-tables --region "$REGION" \
    --filters "Name=vpc-id,Values=$VPC_ID" "Name=tag:Name,Values=$TRANSIT_RT_NAME" \
    --query 'RouteTables[0].RouteTableId' --output text 2>/dev/null || echo "None")

  if [[ "$TRANSIT_RT_ID" == "None" || -z "$TRANSIT_RT_ID" ]]; then
    TRANSIT_RT_ID=$(aws ec2 create-route-table --region "$REGION" \
      --vpc-id "$VPC_ID" \
      --tag-specifications "ResourceType=route-table,Tags=[{Key=Name,Value=$TRANSIT_RT_NAME},{Key=$TAG_KEY,Value=$TAG_VAL}]" \
      --query 'RouteTable.RouteTableId' --output text)
    echo "  Created route table: $TRANSIT_RT_ID"
  else
    echo "  Route table exists: $TRANSIT_RT_ID"
  fi

  aws ec2 create-route --region "$REGION" \
    --route-table-id "$TRANSIT_RT_ID" \
    --destination-cidr-block "0.0.0.0/0" \
    --nat-gateway-id "$NAT_GW" > /dev/null 2>&1 || true

  # Only associate ctlplane subnets with NAT route table
  for cluster in osp-1 osp-2; do
    sid="${SUBNET_IDS[${cluster}-ctlplane]}"
    EXISTING_ASSOC=$(aws ec2 describe-route-tables --region "$REGION" \
      --filters "Name=association.subnet-id,Values=$sid" "Name=route-table-id,Values=$TRANSIT_RT_ID" \
      --query 'RouteTables[0].RouteTableId' --output text 2>/dev/null || echo "None")
    if [[ "$EXISTING_ASSOC" == "$TRANSIT_RT_ID" ]]; then
      echo "  ${cluster} ctlplane subnet already associated"
    else
      aws ec2 associate-route-table --region "$REGION" \
        --route-table-id "$TRANSIT_RT_ID" \
        --subnet-id "$sid" > /dev/null
      echo "  Associated ${cluster} ctlplane subnet ($sid)"
    fi
  done
fi
echo ""

# --- Security group ---
echo "Creating EDPM security group..."
SG_ID=$(aws ec2 describe-security-groups --region "$REGION" \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=group-name,Values=$SG_NAME" \
  --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || echo "None")

if [[ "$SG_ID" == "None" || -z "$SG_ID" ]]; then
  SG_ID=$(aws ec2 create-security-group --region "$REGION" \
    --vpc-id "$VPC_ID" \
    --group-name "$SG_NAME" \
    --description "HCP-OSP demo EDPM compute nodes" \
    --tag-specifications "ResourceType=security-group,Tags=[{Key=Name,Value=$SG_NAME},{Key=$TAG_KEY,Value=$TAG_VAL}]" \
    --query 'GroupId' --output text)

  aws ec2 authorize-security-group-ingress --region "$REGION" \
    --group-id "$SG_ID" \
    --ip-permissions \
      "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[{CidrIp=0.0.0.0/0,Description=SSH}]" \
      "IpProtocol=icmp,FromPort=-1,ToPort=-1,IpRanges=[{CidrIp=0.0.0.0/0,Description=ICMP}]" \
      "IpProtocol=-1,IpRanges=[{CidrIp=$VPC_CIDR,Description=All VPC traffic}]" \
    > /dev/null

  echo "  Created: $SG_ID"
else
  echo "  Already exists: $SG_ID"
fi
echo ""

# --- SSH key pair ---
echo "Creating EC2 key pair ($KEY_NAME)..."
if aws ec2 describe-key-pairs --region "$REGION" --key-names "$KEY_NAME" &>/dev/null; then
  echo "  Key pair already exists."
  if [[ -f "$KEY_FILE" ]]; then
    echo "  Private key: $KEY_FILE"
  else
    echo "  WARNING: Private key not found at $KEY_FILE"
  fi
else
  mkdir -p "$HOME/.ssh"
  aws ec2 create-key-pair --region "$REGION" \
    --key-name "$KEY_NAME" \
    --query 'KeyMaterial' --output text > "$KEY_FILE"
  chmod 600 "$KEY_FILE"
  echo "  Created and saved to: $KEY_FILE"
fi
echo ""

# --- Find RHEL 9.4 AMI ---
echo "Finding RHEL 9.4 AMI..."
RHEL_AMI=$(aws ec2 describe-images --region "$REGION" \
  --owners "309956199498" \
  --filters \
    "Name=name,Values=RHEL-9.4*-x86_64-*" \
    "Name=architecture,Values=x86_64" \
    "Name=state,Values=available" \
  --query 'sort_by(Images, &CreationDate)[-1].ImageId' --output text 2>/dev/null || echo "")

if [[ -z "$RHEL_AMI" || "$RHEL_AMI" == "None" ]]; then
  echo "Error: could not find RHEL 9.4 AMI" >&2
  exit 1
fi
echo "  AMI: $RHEL_AMI"
echo ""

# --- EDPM user-data ---
EDPM_USERDATA=$(cat <<'USERDATA'
#!/bin/bash
set -ex

dnf install -y podman python3 python3-pip openssh-server
systemctl enable --now sshd

sed -i 's/^manage_repos = 0/manage_repos = 1/' /etc/rhsm/rhsm.conf

sysctl -w net.ipv4.ip_forward=1
echo "net.ipv4.ip_forward = 1" >> /etc/sysctl.d/99-edpm.conf
USERDATA
)

# --- Launch EDPM instances ---
launch_edpm() {
  local name="$1" subnet_id="$2" private_ip="$3" cluster_tag="$4"

  existing=$(aws ec2 describe-instances --region "$REGION" \
    --filters "Name=tag:Name,Values=$name" \
      "Name=instance-state-name,Values=running,pending,stopped" \
    --query 'Reservations[].Instances[0].InstanceId' --output text 2>/dev/null || echo "None")

  if [[ "$existing" != "None" && -n "$existing" ]]; then
    echo "  Already exists: $name ($existing)" >&2
    echo "$existing"
    return
  fi

  local instance_id
  instance_id=$(aws ec2 run-instances --region "$REGION" \
    --image-id "$RHEL_AMI" \
    --instance-type "$EDPM_INSTANCE_TYPE" \
    --subnet-id "$subnet_id" \
    --private-ip-address "$private_ip" \
    --security-group-ids "$SG_ID" \
    --key-name "$KEY_NAME" \
    --block-device-mappings "DeviceName=/dev/sda1,Ebs={VolumeSize=100,VolumeType=gp3,Encrypted=true}" \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$name},{Key=$TAG_KEY,Value=$TAG_VAL},{Key=hcp-osp-cluster,Value=$cluster_tag}]" \
    --user-data "$EDPM_USERDATA" \
    --query 'Instances[0].InstanceId' --output text)

  echo "  Created: $name ($instance_id)" >&2
  echo "$instance_id"
}

echo "Launching EDPM compute nodes (on ctlplane subnets)..."
declare -A EDPM_IDS
for cluster in osp-1 osp-2; do
  third="${OSP_SUBNETS[${cluster}-ctlplane]}"
  ctlplane_subnet="${SUBNET_IDS[${cluster}-ctlplane]}"
  for node_idx in 0 1; do
    ip="${VPC_PREFIX}.${third}.$((10 + node_idx))"
    name="hcp-${cluster}-edpm-$((node_idx + 1))"
    EDPM_IDS[${cluster}-${node_idx}]=$(launch_edpm "$name" "$ctlplane_subnet" "$ip" "hcp-${cluster}")
  done
done
echo ""

echo "Waiting for all EDPM instances to be running..."
ALL_EDPM_IDS=()
for key in "${!EDPM_IDS[@]}"; do
  ALL_EDPM_IDS+=("${EDPM_IDS[$key]}")
done
aws ec2 wait instance-running --region "$REGION" --instance-ids "${ALL_EDPM_IDS[@]}"

echo "Disabling source/dest check on EDPM instances..."
for iid in "${ALL_EDPM_IDS[@]}"; do
  primary_eni=$(aws ec2 describe-instances --region "$REGION" \
    --instance-ids "$iid" \
    --query 'Reservations[0].Instances[0].NetworkInterfaces[0].NetworkInterfaceId' --output text)
  aws ec2 modify-network-interface-attribute --region "$REGION" \
    --network-interface-id "$primary_eni" \
    --no-source-dest-check > /dev/null
done
echo "  Done."
echo ""

# --- EDPM additional ENIs (internalapi, storage, tenant) ---
echo "Creating additional ENIs on EDPM nodes..."
EDPM_EXTRA_NETS=("internalapi" "storage" "tenant")
for cluster in osp-1 osp-2; do
  for node_idx in 0 1; do
    instance_id="${EDPM_IDS[${cluster}-${node_idx}]}"
    node_name="hcp-${cluster}-edpm-$((node_idx + 1))"
    device_idx=1
    for net in "${EDPM_EXTRA_NETS[@]}"; do
      third="${OSP_SUBNETS[${cluster}-${net}]}"
      subnet_id="${SUBNET_IDS[${cluster}-${net}]}"
      ip="${VPC_PREFIX}.${third}.$((10 + node_idx))"
      eni_name="${node_name}-${net}"
      eni_id=$(create_eni "$subnet_id" "$ip" "$eni_name ENI" "$eni_name" "$SG_ID")
      attach_eni "$instance_id" "$eni_id" "$device_idx"
      device_idx=$((device_idx + 1))
    done
  done
done
echo ""

# --- Hub worker ENIs (4 per worker in target AZ) ---
echo "Creating hub worker ENIs (4 bridges per worker)..."
for cluster in osp-1 osp-2; do
  read -ra worker_ids <<< "${CLUSTER_WORKERS[$cluster]}"
  worker_num=0
  for worker_id in "${worker_ids[@]}"; do
    echo "  Worker $worker_id (${cluster}):"
    device_idx=1
    for i in "${!NETWORKS[@]}"; do
      net="${NETWORKS[$i]}"
      third="${OSP_SUBNETS[${cluster}-${net}]}"
      subnet_id="${SUBNET_IDS[${cluster}-${net}]}"
      ip="${VPC_PREFIX}.${third}.$((5 + worker_num))"
      eni_name="hcp-${cluster}-hub-${net}-w${worker_num}"
      eni_id=$(create_eni "$subnet_id" "$ip" "Hub worker ${net}" "$eni_name" "$SG_ID")
      attach_eni "$worker_id" "$eni_id" "$device_idx"
      device_idx=$((device_idx + 1))
    done
    worker_num=$((worker_num + 1))
  done
done
echo ""

# --- Apply NMState NNCPs on hub workers (OVN localnet) ---
echo "Applying NMState NNCPs to create OVS bridges with localnet mappings..."
echo "  (Waiting 30s for ENIs to settle...)"
sleep 30

# Expected interface names: device index N → enp(39+N)s0 on RHCOS/AWS ENA
IFACE_MAP=(enp40s0 enp41s0 enp42s0 enp43s0)

# Localnet names per cluster (must match NAD config name field)
declare -A LOCALNET_NAMES
LOCALNET_NAMES[osp-1-ctlplane]="osp1-ctlplane"
LOCALNET_NAMES[osp-1-internalapi]="osp1-intapi"
LOCALNET_NAMES[osp-1-storage]="osp1-storage"
LOCALNET_NAMES[osp-1-tenant]="osp1-tenant"
LOCALNET_NAMES[osp-2-ctlplane]="osp2-ctlplane"
LOCALNET_NAMES[osp-2-internalapi]="osp2-intapi"
LOCALNET_NAMES[osp-2-storage]="osp2-storage"
LOCALNET_NAMES[osp-2-tenant]="osp2-tenant"

# Clean up old linux-bridge NNCPs if they exist
echo "  Cleaning up old linux-bridge NNCPs..."
oc get nncp --no-headers -o name 2>/dev/null | grep -E '^nodenetworkconfigurationpolicy.nmstate.io/br-' | while read -r old_nncp; do
  oc delete "$old_nncp" 2>/dev/null || true
done || true

for cluster in osp-1 osp-2; do
  read -ra worker_ids <<< "${CLUSTER_WORKERS[$cluster]}"
  for worker_id in "${worker_ids[@]}"; do
    node_name=$(oc get nodes -o json | jq -r --arg iid "$worker_id" \
      '.items[] | select(.spec.providerID | contains($iid)) | .metadata.name')

    if [[ -z "$node_name" ]]; then
      echo "  WARNING: Could not find node name for instance $worker_id, skipping NNCP"
      continue
    fi

    echo "  Applying OVS bridge NNCP for node $node_name ($worker_id)..."

    # Build OVS bridge interfaces YAML
    OVS_INTERFACES=""
    for i in "${!BRIDGE_NAMES[@]}"; do
      bridge="${BRIDGE_NAMES[$i]}"
      iface="${IFACE_MAP[$i]}"
      OVS_INTERFACES+="
      - name: ${bridge}
        type: ovs-bridge
        state: up
        bridge:
          port:
            - name: ${iface}"
    done

    oc apply -f - <<EOF
apiVersion: nmstate.io/v1
kind: NodeNetworkConfigurationPolicy
metadata:
  name: osp-bridges-${node_name}
spec:
  nodeSelector:
    kubernetes.io/hostname: ${node_name}
  desiredState:
    interfaces:${OVS_INTERFACES}
EOF
    echo "    Applied OVS bridges"
  done
done

echo ""
echo "Waiting for OVS bridge NNCPs to become available..."
NNCP_READY=false
for attempt in $(seq 1 30); do
  DEGRADED=$(oc get nncp --no-headers 2>/dev/null | grep -c "Degraded" || true)
  PROGRESSING=$(oc get nncp --no-headers 2>/dev/null | grep -c "Progressing" || true)
  if [[ "$DEGRADED" -gt 0 ]]; then
    echo "  ERROR: Some NNCPs are Degraded. Check: oc get nncp"
    break
  fi
  if [[ "$PROGRESSING" -eq 0 ]]; then
    NNCP_READY=true
    echo "  All OVS bridge NNCPs are available."
    break
  fi
  echo "  Waiting... ($attempt/30)"
  sleep 10
done

if [[ "$NNCP_READY" != "true" ]]; then
  echo "  WARNING: OVS bridge NNCPs did not become ready. Bridge-mappings may fail."
fi

echo ""
echo "Applying OVN localnet bridge-mappings..."
for cluster in osp-1 osp-2; do
  read -ra worker_ids <<< "${CLUSTER_WORKERS[$cluster]}"
  for worker_id in "${worker_ids[@]}"; do
    node_name=$(oc get nodes -o json | jq -r --arg iid "$worker_id" \
      '.items[] | select(.spec.providerID | contains($iid)) | .metadata.name')

    if [[ -z "$node_name" ]]; then
      echo "  WARNING: Could not find node name for instance $worker_id, skipping"
      continue
    fi

    echo "  Applying bridge-mappings for node $node_name..."

    BRIDGE_MAPPINGS=""
    for i in "${!NETWORKS[@]}"; do
      net="${NETWORKS[$i]}"
      bridge="${BRIDGE_NAMES[$i]}"
      localnet="${LOCALNET_NAMES[${cluster}-${net}]}"
      BRIDGE_MAPPINGS+="
        - localnet: ${localnet}
          bridge: ${bridge}
          state: present"
    done

    oc apply -f - <<EOF
apiVersion: nmstate.io/v1
kind: NodeNetworkConfigurationPolicy
metadata:
  name: osp-localnet-${node_name}
spec:
  nodeSelector:
    kubernetes.io/hostname: ${node_name}
  desiredState:
    ovn:
      bridge-mappings:${BRIDGE_MAPPINGS}
EOF
    echo "    Applied localnet mappings"
  done
done
echo ""

# --- Write AZ config for NodePool patching ---
echo "Writing AZ configuration..."
cat > "${SCRIPT_DIR}/.az-config" <<EOF
OSP1_AZ=${OSP1_AZ}
OSP2_AZ=${OSP2_AZ}
EOF
echo "  Saved to ${SCRIPT_DIR}/.az-config"
echo "  Update NodePool nodeSelector topology.kubernetes.io/zone with these values."
echo ""

# --- Summary ---
echo "=============================================="
echo "  HCP-OSP Demo: Infrastructure Summary"
echo "=============================================="
echo ""
echo "  VPC:              $VPC_ID ($VPC_CIDR)"
echo "  Security group:   $SG_ID ($SG_NAME)"
echo "  SSH key:          $KEY_FILE"
echo ""
for cluster in osp-1 osp-2; do
  az="${CLUSTER_AZ[$cluster]}"
  echo "  ${cluster} (AZ: ${az}):"
  for net in "${NETWORKS[@]}"; do
    third="${OSP_SUBNETS[${cluster}-${net}]}"
    sid="${SUBNET_IDS[${cluster}-${net}]}"
    echo "    ${net}: ${VPC_PREFIX}.${third}.0/24 ($sid)"
  done
  for node_idx in 0 1; do
    iid="${EDPM_IDS[${cluster}-${node_idx}]}"
    third="${OSP_SUBNETS[${cluster}-ctlplane]}"
    ip="${VPC_PREFIX}.${third}.$((10 + node_idx))"
    echo "    EDPM node $((node_idx+1)): $iid ($ip)"
  done
  echo ""
done

echo "=============================================="
echo "  NEXT STEPS"
echo "=============================================="
echo ""
echo "  1. Verify NNCPs are applied:"
echo "       oc get nncp"
echo ""
echo "  2. Verify bridges on hub workers:"
echo "       oc debug node/<worker> -- chroot /host ip link show br-ctlplane"
echo ""
echo "  3. Update NodePool nodeSelector with AZ values:"
echo "       osp-1: $OSP1_AZ"
echo "       osp-2: $OSP2_AZ"
echo ""
echo "  4. Deploy HCP clusters and then OSP:"
echo "       ./deploy-osp.sh"
