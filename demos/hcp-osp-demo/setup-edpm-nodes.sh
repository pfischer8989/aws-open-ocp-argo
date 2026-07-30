#!/usr/bin/env bash
set -euo pipefail

# Creates the AWS infrastructure for EDPM compute nodes:
#   1. Two VPC transit subnets (one per OSP instance)
#   2. Security group for EDPM traffic
#   3. EC2 key pair for SSH access
#   4. 4x RHEL 9.4 EC2 instances (2 per OSP instance)
#   5. ENIs on hub worker nodes for transit subnet connectivity
#
# Prerequisites:
#   - aws CLI configured with credentials
#   - oc CLI logged into the hub cluster
#   - jq installed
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

# Find all running worker instances
WORKER_INSTANCES=$(aws ec2 describe-instances --region "$REGION" \
  --filters \
    "Name=tag:kubernetes.io/cluster/${INFRA_NAME},Values=owned" \
    "Name=instance-state-name,Values=running" \
  --query 'Reservations[].Instances[?Tags[?Key==`Name` && contains(Value, `worker`)]].{Id:InstanceId,Az:Placement.AvailabilityZone}' \
  --output json | jq -c '.[] | .[]')

WORKER_COUNT=$(echo "$WORKER_INSTANCES" | wc -l)
echo "  Workers:  $WORKER_COUNT running"

# Pick the first two workers for ENI attachment (one per transit subnet)
WORKER_1=$(echo "$WORKER_INSTANCES" | head -1)
WORKER_2=$(echo "$WORKER_INSTANCES" | head -2 | tail -1)
WORKER_1_ID=$(echo "$WORKER_1" | jq -r '.Id')
WORKER_1_AZ=$(echo "$WORKER_1" | jq -r '.Az')
WORKER_2_ID=$(echo "$WORKER_2" | jq -r '.Id')
WORKER_2_AZ=$(echo "$WORKER_2" | jq -r '.Az')

echo "  Worker 1: $WORKER_1_ID ($WORKER_1_AZ)"
echo "  Worker 2: $WORKER_2_ID ($WORKER_2_AZ)"
echo ""

# --- Transit subnet CIDRs ---
OSP1_TRANSIT_CIDR="${VPC_PREFIX}.210.0/24"
OSP2_TRANSIT_CIDR="${VPC_PREFIX}.212.0/24"

# Static IPs within transit subnets (AWS reserves .0-.3)
OSP1_EDPM_1_IP="${VPC_PREFIX}.210.10"
OSP1_EDPM_2_IP="${VPC_PREFIX}.210.11"
OSP1_HUB_ENI_IP="${VPC_PREFIX}.210.5"
OSP2_EDPM_1_IP="${VPC_PREFIX}.212.10"
OSP2_EDPM_2_IP="${VPC_PREFIX}.212.11"
OSP2_HUB_ENI_IP="${VPC_PREFIX}.212.5"

echo "  OSP-1 transit: $OSP1_TRANSIT_CIDR"
echo "    EDPM nodes:  $OSP1_EDPM_1_IP, $OSP1_EDPM_2_IP"
echo "    Hub ENI:     $OSP1_HUB_ENI_IP"
echo "  OSP-2 transit: $OSP2_TRANSIT_CIDR"
echo "    EDPM nodes:  $OSP2_EDPM_1_IP, $OSP2_EDPM_2_IP"
echo "    Hub ENI:     $OSP2_HUB_ENI_IP"
echo ""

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
    echo "  $eni_id already attached to $instance_id"
    return
  elif [[ "$current_attach" != "None" && -n "$current_attach" ]]; then
    echo "  WARNING: $eni_id attached to different instance $current_attach, skipping"
    return
  fi

  aws ec2 attach-network-interface --region "$REGION" \
    --instance-id "$instance_id" \
    --network-interface-id "$eni_id" \
    --device-index "$device_index" > /dev/null
  echo "  Attached $eni_id to $instance_id at device-index $device_index"
}

# --- Transit subnets ---
echo "Creating transit subnets..."
OSP1_SUBNET_ID=$(create_subnet "$OSP1_TRANSIT_CIDR" "$WORKER_1_AZ" "hcp-osp-1-edpm-transit")
OSP2_SUBNET_ID=$(create_subnet "$OSP2_TRANSIT_CIDR" "$WORKER_2_AZ" "hcp-osp-2-edpm-transit")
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
      "IpProtocol=-1,IpRanges=[{CidrIp=$OSP1_TRANSIT_CIDR,Description=OSP-1 transit}]" \
      "IpProtocol=-1,IpRanges=[{CidrIp=$OSP2_TRANSIT_CIDR,Description=OSP-2 transit}]" \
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
    echo "           Delete the key pair and re-run if needed:"
    echo "           aws ec2 delete-key-pair --region $REGION --key-name $KEY_NAME"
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
  echo "Error: could not find RHEL 9.4 AMI (owner 309956199498)" >&2
  echo "       You may need a Red Hat Cloud Access subscription." >&2
  exit 1
fi
echo "  AMI: $RHEL_AMI"
echo ""

# --- Find a public subnet for SSH access ---
PUBLIC_SUBNET_1=$(aws ec2 describe-subnets --region "$REGION" \
  --filters \
    "Name=vpc-id,Values=$VPC_ID" \
    "Name=availability-zone,Values=$WORKER_1_AZ" \
    "Name=tag:Name,Values=*public*" \
  --query 'Subnets[0].SubnetId' --output text 2>/dev/null || echo "None")

PUBLIC_SUBNET_2=$(aws ec2 describe-subnets --region "$REGION" \
  --filters \
    "Name=vpc-id,Values=$VPC_ID" \
    "Name=availability-zone,Values=$WORKER_2_AZ" \
    "Name=tag:Name,Values=*public*" \
  --query 'Subnets[0].SubnetId' --output text 2>/dev/null || echo "None")

# --- EDPM user-data ---
EDPM_USERDATA=$(cat <<'USERDATA'
#!/bin/bash
set -ex

dnf install -y podman python3 python3-pip openssh-server
systemctl enable --now sshd

sysctl -w net.ipv4.ip_forward=1
echo "net.ipv4.ip_forward = 1" >> /etc/sysctl.d/99-edpm.conf
USERDATA
)

# --- Launch EDPM instances ---
launch_edpm() {
  local name="$1" subnet_id="$2" private_ip="$3" public_subnet="$4" cluster_tag="$5"

  existing=$(aws ec2 describe-instances --region "$REGION" \
    --filters "Name=tag:Name,Values=$name" \
      "Name=instance-state-name,Values=running,pending,stopped" \
    --query 'Reservations[].Instances[0].InstanceId' --output text 2>/dev/null || echo "None")

  if [[ "$existing" != "None" && -n "$existing" ]]; then
    echo "  Already exists: $name ($existing)" >&2
    echo "$existing"
    return
  fi

  # Launch on transit subnet with static IP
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

echo "Launching EDPM compute nodes..."
OSP1_EDPM_1_ID=$(launch_edpm "hcp-osp-1-edpm-1" "$OSP1_SUBNET_ID" "$OSP1_EDPM_1_IP" "$PUBLIC_SUBNET_1" "hcp-osp-1")
OSP1_EDPM_2_ID=$(launch_edpm "hcp-osp-1-edpm-2" "$OSP1_SUBNET_ID" "$OSP1_EDPM_2_IP" "$PUBLIC_SUBNET_1" "hcp-osp-1")
OSP2_EDPM_1_ID=$(launch_edpm "hcp-osp-2-edpm-1" "$OSP2_SUBNET_ID" "$OSP2_EDPM_1_IP" "$PUBLIC_SUBNET_2" "hcp-osp-2")
OSP2_EDPM_2_ID=$(launch_edpm "hcp-osp-2-edpm-2" "$OSP2_SUBNET_ID" "$OSP2_EDPM_2_IP" "$PUBLIC_SUBNET_2" "hcp-osp-2")
echo ""

echo "Waiting for all instances to be running..."
ALL_IDS=("$OSP1_EDPM_1_ID" "$OSP1_EDPM_2_ID" "$OSP2_EDPM_1_ID" "$OSP2_EDPM_2_ID")
aws ec2 wait instance-running --region "$REGION" --instance-ids "${ALL_IDS[@]}"

# Disable source/dest check on each instance's primary ENI
echo "Disabling source/dest check on EDPM instances..."
for iid in "${ALL_IDS[@]}"; do
  primary_eni=$(aws ec2 describe-instances --region "$REGION" \
    --instance-ids "$iid" \
    --query 'Reservations[0].Instances[0].NetworkInterfaces[0].NetworkInterfaceId' --output text)
  aws ec2 modify-network-interface-attribute --region "$REGION" \
    --network-interface-id "$primary_eni" \
    --no-source-dest-check > /dev/null
done
echo "  Done."
echo ""

# --- Hub worker ENIs (for transit subnet L2 adjacency) ---
echo "Creating hub worker ENIs for transit subnet connectivity..."
OSP1_HUB_ENI=$(create_eni "$OSP1_SUBNET_ID" "$OSP1_HUB_ENI_IP" "HCP-OSP-1 hub worker transit" "hcp-osp-1-hub-transit" "$SG_ID")
OSP2_HUB_ENI=$(create_eni "$OSP2_SUBNET_ID" "$OSP2_HUB_ENI_IP" "HCP-OSP-2 hub worker transit" "hcp-osp-2-hub-transit" "$SG_ID")
echo ""

echo "Attaching hub worker ENIs..."

# Find next available device index for each worker
get_next_device_index() {
  local instance_id="$1"
  aws ec2 describe-instances --region "$REGION" \
    --instance-ids "$instance_id" \
    --query 'Reservations[0].Instances[0].NetworkInterfaces[].Attachment.DeviceIndex' \
    --output text | tr '\t' '\n' | sort -n | tail -1 | awk '{print $1 + 1}'
}

W1_NEXT_IDX=$(get_next_device_index "$WORKER_1_ID")
W2_NEXT_IDX=$(get_next_device_index "$WORKER_2_ID")

attach_eni "$WORKER_1_ID" "$OSP1_HUB_ENI" "$W1_NEXT_IDX"
attach_eni "$WORKER_2_ID" "$OSP2_HUB_ENI" "$W2_NEXT_IDX"
echo ""

# --- Summary ---
echo "=============================================="
echo "  HCP-OSP Demo: EDPM Infrastructure Summary"
echo "=============================================="
echo ""
echo "  VPC:                $VPC_ID ($VPC_CIDR)"
echo "  Security group:     $SG_ID ($SG_NAME)"
echo "  SSH key:            $KEY_FILE"
echo ""
echo "  OSP Instance 1 (hcp-osp-1):"
echo "    Transit subnet:   $OSP1_SUBNET_ID ($OSP1_TRANSIT_CIDR)"
echo "    Hub worker ENI:   $OSP1_HUB_ENI ($OSP1_HUB_ENI_IP)"
echo "    EDPM node 1:      $OSP1_EDPM_1_ID ($OSP1_EDPM_1_IP)"
echo "    EDPM node 2:      $OSP1_EDPM_2_ID ($OSP1_EDPM_2_IP)"
echo ""
echo "  OSP Instance 2 (hcp-osp-2):"
echo "    Transit subnet:   $OSP2_SUBNET_ID ($OSP2_TRANSIT_CIDR)"
echo "    Hub worker ENI:   $OSP2_HUB_ENI ($OSP2_HUB_ENI_IP)"
echo "    EDPM node 1:      $OSP2_EDPM_1_ID ($OSP2_EDPM_1_IP)"
echo "    EDPM node 2:      $OSP2_EDPM_2_ID ($OSP2_EDPM_2_IP)"
echo ""
echo "=============================================="
echo "  SSH ACCESS"
echo "=============================================="
echo ""
echo "  ssh -i $KEY_FILE ec2-user@$OSP1_EDPM_1_IP"
echo "  ssh -i $KEY_FILE ec2-user@$OSP1_EDPM_2_IP"
echo "  ssh -i $KEY_FILE ec2-user@$OSP2_EDPM_1_IP"
echo "  ssh -i $KEY_FILE ec2-user@$OSP2_EDPM_2_IP"
echo ""
echo "  NOTE: SSH from a bastion or jump host within the VPC,"
echo "        or add a public IP / Elastic IP for direct access."
echo ""
echo "=============================================="
echo "  NEXT STEPS"
echo "=============================================="
echo ""
echo "  1. Verify SSH access to all EDPM nodes"
echo "  2. Ensure HCP clusters are fully ready:"
echo "       oc get hostedcluster -n clusters"
echo "  3. Deploy OSP into the HCP clusters:"
echo "       ./deploy-osp.sh"
