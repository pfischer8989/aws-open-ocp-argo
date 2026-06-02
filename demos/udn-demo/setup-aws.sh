#!/usr/bin/env bash
set -euo pipefail

# Creates the AWS infrastructure for the UDN VRF-Lite demo:
#   1. Two VPC subnets (blue transit, red transit)
#   2. Security group for the FRR EC2 instance
#   3. ENIs for the OCP node and FRR EC2 (one per tenant subnet)
#   4. FRR EC2 instance (Fedora, with FRR configured via user-data)
#   5. Attaches ENIs and disables source/dest checks
#
# Prerequisites:
#   - aws CLI configured with credentials
#   - oc CLI logged into the cluster
#   - jq installed
#
# Usage:
#   export KUBECONFIG=/path/to/kubeconfig
#   ./setup-aws.sh
#
# The script auto-creates an EC2 key pair (udn-demo-frr-key) and saves
# the private key to ~/.ssh/udn-demo-frr-key.pem. The FRR EC2 instance
# gets a public IP and SSH is open from the internet.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "=== UDN Demo: AWS Infrastructure Setup ==="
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

# Find VPC
VPC_ID=$(aws ec2 describe-vpcs --region "$REGION" \
  --filters "Name=tag:kubernetes.io/cluster/${INFRA_NAME},Values=owned" \
  --query 'Vpcs[0].VpcId' --output text)

if [[ "$VPC_ID" == "None" || -z "$VPC_ID" ]]; then
  echo "Error: could not find VPC for cluster $INFRA_NAME" >&2
  exit 1
fi
echo "  VPC:      $VPC_ID"

# Find a worker node instance (first one only)
OCP_INSTANCE_ID=$(aws ec2 describe-instances --region "$REGION" \
  --filters \
    "Name=tag:kubernetes.io/cluster/${INFRA_NAME},Values=owned" \
    "Name=instance-state-name,Values=running" \
  --query 'Reservations[].Instances[?Tags[?Key==`Name` && contains(Value, `worker`)]].InstanceId | [0]' \
  --output text)

if [[ -z "$OCP_INSTANCE_ID" || "$OCP_INSTANCE_ID" == "None" ]]; then
  # Try master nodes for SNO
  OCP_INSTANCE_ID=$(aws ec2 describe-instances --region "$REGION" \
    --filters \
      "Name=tag:kubernetes.io/cluster/${INFRA_NAME},Values=owned" \
      "Name=instance-state-name,Values=running" \
    --query 'Reservations[].Instances[?Tags[?Key==`Name` && contains(Value, `master`)]].InstanceId | [0]' \
    --output text)
fi

if [[ -z "$OCP_INSTANCE_ID" ]]; then
  echo "Error: could not find a running OCP node instance" >&2
  exit 1
fi
echo "  OCP node: $OCP_INSTANCE_ID"

# Get the node's AZ and existing subnet
OCP_AZ=$(aws ec2 describe-instances --region "$REGION" \
  --instance-ids "$OCP_INSTANCE_ID" \
  --query 'Reservations[0].Instances[0].Placement.AvailabilityZone' --output text)

OCP_SUBNET_ID=$(aws ec2 describe-instances --region "$REGION" \
  --instance-ids "$OCP_INSTANCE_ID" \
  --query 'Reservations[0].Instances[0].SubnetId' --output text)

echo "  AZ:       $OCP_AZ"
echo "  Subnet:   $OCP_SUBNET_ID"

# Find a public subnet in the same AZ for the FRR EC2 (needs public IP for SSH)
FRR_SUBNET_ID=$(aws ec2 describe-subnets --region "$REGION" \
  --filters \
    "Name=vpc-id,Values=$VPC_ID" \
    "Name=availability-zone,Values=$OCP_AZ" \
    "Name=map-public-ip-on-launch,Values=true" \
  --query 'Subnets[0].SubnetId' --output text 2>/dev/null || echo "None")

if [[ "$FRR_SUBNET_ID" == "None" || -z "$FRR_SUBNET_ID" ]]; then
  # Fall back: look for subnets tagged "public" in the name
  FRR_SUBNET_ID=$(aws ec2 describe-subnets --region "$REGION" \
    --filters \
      "Name=vpc-id,Values=$VPC_ID" \
      "Name=availability-zone,Values=$OCP_AZ" \
      "Name=tag:Name,Values=*public*" \
    --query 'Subnets[0].SubnetId' --output text 2>/dev/null || echo "None")
fi

if [[ "$FRR_SUBNET_ID" == "None" || -z "$FRR_SUBNET_ID" ]]; then
  echo "  WARNING: No public subnet found in $OCP_AZ, using OCP subnet for FRR EC2"
  echo "           (instance may not get a public IP)"
  FRR_SUBNET_ID="$OCP_SUBNET_ID"
fi
echo "  FRR subnet (public): $FRR_SUBNET_ID"
echo ""

# --- Transit subnets (must be within the VPC CIDR) ---
VPC_CIDR=$(aws ec2 describe-vpcs --region "$REGION" --vpc-ids "$VPC_ID" \
  --query 'Vpcs[0].CidrBlock' --output text)
echo "  VPC CIDR: $VPC_CIDR"

# Use .200 and .202 offsets in the VPC's second octet range.
# For a 10.0.0.0/16 VPC this gives 10.0.200.0/28 and 10.0.202.0/28.
# AWS reserves .0-.3 in every subnet, so usable IPs start at .4.
VPC_PREFIX=$(echo "$VPC_CIDR" | cut -d. -f1-2)
BLUE_CIDR="${VPC_PREFIX}.200.0/28"
RED_CIDR="${VPC_PREFIX}.202.0/28"
BLUE_FRR_IP="${VPC_PREFIX}.200.4"
BLUE_OCP_IP="${VPC_PREFIX}.200.5"
RED_FRR_IP="${VPC_PREFIX}.202.4"
RED_OCP_IP="${VPC_PREFIX}.202.5"

echo "  Blue transit: $BLUE_CIDR"
echo "  Red transit:  $RED_CIDR"
echo ""

# Tag prefix for cleanup
TAG_KEY="udn-demo"
TAG_VAL="true"

echo "Creating blue transit subnet ($BLUE_CIDR)..."
BLUE_SUBNET_ID=$(aws ec2 describe-subnets --region "$REGION" \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=cidr-block,Values=$BLUE_CIDR" \
  --query 'Subnets[0].SubnetId' --output text 2>/dev/null || echo "None")

if [[ "$BLUE_SUBNET_ID" == "None" || -z "$BLUE_SUBNET_ID" ]]; then
  BLUE_SUBNET_ID=$(aws ec2 create-subnet --region "$REGION" \
    --vpc-id "$VPC_ID" \
    --cidr-block "$BLUE_CIDR" \
    --availability-zone "$OCP_AZ" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=udn-demo-blue-transit},{Key=$TAG_KEY,Value=$TAG_VAL}]" \
    --query 'Subnet.SubnetId' --output text)
  echo "  Created: $BLUE_SUBNET_ID"
else
  echo "  Already exists: $BLUE_SUBNET_ID"
fi

echo "Creating red transit subnet ($RED_CIDR)..."
RED_SUBNET_ID=$(aws ec2 describe-subnets --region "$REGION" \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=cidr-block,Values=$RED_CIDR" \
  --query 'Subnets[0].SubnetId' --output text 2>/dev/null || echo "None")

if [[ "$RED_SUBNET_ID" == "None" || -z "$RED_SUBNET_ID" ]]; then
  RED_SUBNET_ID=$(aws ec2 create-subnet --region "$REGION" \
    --vpc-id "$VPC_ID" \
    --cidr-block "$RED_CIDR" \
    --availability-zone "$OCP_AZ" \
    --tag-specifications "ResourceType=subnet,Tags=[{Key=Name,Value=udn-demo-red-transit},{Key=$TAG_KEY,Value=$TAG_VAL}]" \
    --query 'Subnet.SubnetId' --output text)
  echo "  Created: $RED_SUBNET_ID"
else
  echo "  Already exists: $RED_SUBNET_ID"
fi
echo ""

# --- Security group ---
echo "Creating security group for FRR EC2..."
FRR_SG_ID=$(aws ec2 describe-security-groups --region "$REGION" \
  --filters "Name=vpc-id,Values=$VPC_ID" "Name=group-name,Values=udn-demo-frr" \
  --query 'SecurityGroups[0].GroupId' --output text 2>/dev/null || echo "None")

if [[ "$FRR_SG_ID" == "None" || -z "$FRR_SG_ID" ]]; then
  FRR_SG_ID=$(aws ec2 create-security-group --region "$REGION" \
    --vpc-id "$VPC_ID" \
    --group-name "udn-demo-frr" \
    --description "UDN demo FRR stitch EC2 - BGP + ICMP + tenant CIDRs" \
    --tag-specifications "ResourceType=security-group,Tags=[{Key=Name,Value=udn-demo-frr},{Key=$TAG_KEY,Value=$TAG_VAL}]" \
    --query 'GroupId' --output text)

  # BGP (TCP 179) from the VPC CIDR
  aws ec2 authorize-security-group-ingress --region "$REGION" \
    --group-id "$FRR_SG_ID" \
    --ip-permissions \
      "IpProtocol=tcp,FromPort=179,ToPort=179,IpRanges=[{CidrIp=$VPC_CIDR,Description=BGP}]" \
      "IpProtocol=icmp,FromPort=-1,ToPort=-1,IpRanges=[{CidrIp=0.0.0.0/0,Description=ICMP}]" \
      "IpProtocol=-1,IpRanges=[{CidrIp=10.56.0.0/16,Description=Tenant CIDRs}]" \
      "IpProtocol=-1,IpRanges=[{CidrIp=$VPC_CIDR,Description=VPC traffic}]" \
    > /dev/null

  # SSH from anywhere (FRR EC2 gets a public IP)
  aws ec2 authorize-security-group-ingress --region "$REGION" \
    --group-id "$FRR_SG_ID" \
    --ip-permissions \
      "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[{CidrIp=0.0.0.0/0,Description=SSH from internet}]" \
    > /dev/null

  echo "  Created: $FRR_SG_ID"
else
  echo "  Already exists: $FRR_SG_ID"

  # Ensure SSH from internet rule exists on pre-existing SG
  HAS_SSH_OPEN=$(aws ec2 describe-security-groups --region "$REGION" \
    --group-ids "$FRR_SG_ID" \
    --query "SecurityGroups[0].IpPermissions[?FromPort==\`22\` && ToPort==\`22\`].IpRanges[?CidrIp=='0.0.0.0/0'] | []" \
    --output text 2>/dev/null || echo "")

  if [[ -z "$HAS_SSH_OPEN" || "$HAS_SSH_OPEN" == "None" ]]; then
    echo "  Adding SSH from internet rule..."
    aws ec2 authorize-security-group-ingress --region "$REGION" \
      --group-id "$FRR_SG_ID" \
      --ip-permissions \
        "IpProtocol=tcp,FromPort=22,ToPort=22,IpRanges=[{CidrIp=0.0.0.0/0,Description=SSH from internet}]" \
      > /dev/null 2>&1 || true
  fi
fi
echo ""

# --- ENIs for OCP node ---
echo "Creating ENIs for OCP node..."

create_eni() {
  local subnet_id="$1"
  local private_ip="$2"
  local desc="$3"
  local name="$4"
  local eni_id

  existing=$(aws ec2 describe-network-interfaces --region "$REGION" \
    --filters "Name=subnet-id,Values=$subnet_id" "Name=private-ip-address,Values=$private_ip" \
    --query 'NetworkInterfaces[0].NetworkInterfaceId' --output text 2>/dev/null || echo "None")

  if [[ "$existing" == "None" || -z "$existing" ]]; then
    eni_id=$(aws ec2 create-network-interface --region "$REGION" \
      --subnet-id "$subnet_id" \
      --private-ip-address "$private_ip" \
      --description "$desc" \
      --groups "$FRR_SG_ID" \
      --tag-specifications "ResourceType=network-interface,Tags=[{Key=Name,Value=$name},{Key=$TAG_KEY,Value=$TAG_VAL}]" \
      --query 'NetworkInterface.NetworkInterfaceId' --output text)
    echo "  Created $name: $eni_id" >&2
  else
    eni_id="$existing"
    echo "  Already exists $name: $eni_id" >&2
  fi

  # Disable source/dest check
  aws ec2 modify-network-interface-attribute --region "$REGION" \
    --network-interface-id "$eni_id" \
    --no-source-dest-check > /dev/null

  echo "$eni_id"
}

BLUE_OCP_ENI=$(create_eni "$BLUE_SUBNET_ID" "$BLUE_OCP_IP" "UDN demo - OCP node blue transit" "udn-demo-ocp-blue")
RED_OCP_ENI=$(create_eni "$RED_SUBNET_ID" "$RED_OCP_IP" "UDN demo - OCP node red transit" "udn-demo-ocp-red")
echo ""

# --- ENIs for FRR EC2 ---
echo "Creating ENIs for FRR EC2..."
BLUE_FRR_ENI=$(create_eni "$BLUE_SUBNET_ID" "$BLUE_FRR_IP" "UDN demo - FRR EC2 blue transit" "udn-demo-frr-blue")
RED_FRR_ENI=$(create_eni "$RED_SUBNET_ID" "$RED_FRR_IP" "UDN demo - FRR EC2 red transit" "udn-demo-frr-red")
echo ""

# --- Attach ENIs to OCP node ---
echo "Attaching ENIs to OCP node ($OCP_INSTANCE_ID)..."

attach_eni() {
  local instance_id="$1"
  local eni_id="$2"
  local device_index="$3"

  # Check if already attached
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

attach_eni "$OCP_INSTANCE_ID" "$BLUE_OCP_ENI" 1
attach_eni "$OCP_INSTANCE_ID" "$RED_OCP_ENI" 2
echo ""

# --- SSH key pair ---
KEY_NAME="udn-demo-frr-key"
KEY_FILE="$HOME/.ssh/${KEY_NAME}.pem"

echo "Creating EC2 key pair ($KEY_NAME)..."
if aws ec2 describe-key-pairs --region "$REGION" --key-names "$KEY_NAME" &>/dev/null; then
  echo "  Key pair already exists in AWS."
  if [[ -f "$KEY_FILE" ]]; then
    echo "  Private key: $KEY_FILE"
  else
    echo "  WARNING: Private key not found at $KEY_FILE"
    echo "           If you lost the key, delete the key pair and re-run:"
    echo "           aws ec2 delete-key-pair --region $REGION --key-name $KEY_NAME"
  fi
else
  mkdir -p "$HOME/.ssh"
  aws ec2 create-key-pair --region "$REGION" \
    --key-name "$KEY_NAME" \
    --query 'KeyMaterial' --output text > "$KEY_FILE"
  chmod 600 "$KEY_FILE"
  echo "  Created key pair and saved private key to: $KEY_FILE"
fi
echo ""

# --- FRR EC2 instance ---
echo "Creating FRR stitch EC2 instance..."

FRR_INSTANCE_ID=$(aws ec2 describe-instances --region "$REGION" \
  --filters "Name=tag:Name,Values=udn-demo-frr-stitch" \
    "Name=instance-state-name,Values=running,pending,stopped" \
  --query 'Reservations[].Instances[0].InstanceId' --output text 2>/dev/null || echo "None")

if [[ "$FRR_INSTANCE_ID" != "None" && -n "$FRR_INSTANCE_ID" ]]; then
  echo "  Already exists: $FRR_INSTANCE_ID"
  # Determine SSH user from the existing instance's AMI
  EXISTING_AMI=$(aws ec2 describe-instances --region "$REGION" \
    --instance-ids "$FRR_INSTANCE_ID" \
    --query 'Reservations[0].Instances[0].ImageId' --output text 2>/dev/null || echo "")
  EXISTING_AMI_NAME=$(aws ec2 describe-images --region "$REGION" \
    --image-ids "$EXISTING_AMI" \
    --query 'Images[0].Name' --output text 2>/dev/null || echo "")
  if [[ "$EXISTING_AMI_NAME" == *"Fedora"* ]]; then
    SSH_USER="fedora"
  else
    SSH_USER="ec2-user"
  fi
else
  # Find latest Fedora Cloud AMI (try 42, 41, 40 in order)
  FRR_AMI=""
  SSH_USER="fedora"
  for FEDORA_VER in 42 41 40; do
    FRR_AMI=$(aws ec2 describe-images --region "$REGION" \
      --owners "125523088429" \
      --filters \
        "Name=name,Values=Fedora-Cloud-Base-AmazonEC2.x86_64-${FEDORA_VER}-*" \
        "Name=architecture,Values=x86_64" \
        "Name=state,Values=available" \
      --query 'sort_by(Images, &CreationDate)[-1].ImageId' --output text 2>/dev/null || echo "")
    if [[ -n "$FRR_AMI" && "$FRR_AMI" != "None" ]]; then
      echo "  Found Fedora $FEDORA_VER AMI: $FRR_AMI"
      break
    fi
    FRR_AMI=""
  done

  if [[ -z "$FRR_AMI" ]]; then
    echo "  No Fedora AMI found. Using Amazon Linux 2023 instead..."
    SSH_USER="ec2-user"
    FRR_AMI=$(aws ec2 describe-images --region "$REGION" \
      --owners "amazon" \
      --filters \
        "Name=name,Values=al2023-ami-2023*-x86_64" \
        "Name=state,Values=available" \
      --query 'sort_by(Images, &CreationDate)[-1].ImageId' --output text)
  fi

  echo "  AMI: $FRR_AMI (SSH user: $SSH_USER)"

  # User-data script to install and configure FRR
  # Uses a non-quoted heredoc so shell variables are expanded
  FRR_USERDATA=$(cat <<USERDATA
#!/bin/bash
set -ex

# Install FRR — Fedora has it in default repos; Amazon Linux needs the
# official FRR RPM repo added first.
if command -v dnf &>/dev/null && dnf info frr &>/dev/null 2>&1; then
  dnf install -y frr iproute
else
  # Amazon Linux 2023 — add the official FRR repo
  cat > /etc/yum.repos.d/frr.repo <<'REPOEOF'
[frr]
name=FRR RPMs
baseurl=https://rpm.frrouting.org/repo/el9/\$basearch
enabled=1
gpgcheck=0
REPOEOF
  dnf install -y frr iproute
fi

# Enable BGP daemon
sed -i 's/^bgpd=no/bgpd=yes/' /etc/frr/daemons 2>/dev/null || true

# Create VRFs
ip link add blue-net type vrf table 200
ip link set blue-net up
ip link add red-net type vrf table 202
ip link set red-net up

# Make VRFs persistent
cat > /etc/NetworkManager/dispatcher.d/99-vrf-setup <<'VRFEOF'
#!/bin/bash
if [[ "\\\$2" == "up" ]]; then
  ip link show blue-net &>/dev/null || { ip link add blue-net type vrf table 200; ip link set blue-net up; }
  ip link show red-net &>/dev/null || { ip link add red-net type vrf table 202; ip link set red-net up; }
fi
VRFEOF
chmod +x /etc/NetworkManager/dispatcher.d/99-vrf-setup

# Enable kernel forwarding
sysctl -w net.ipv4.ip_forward=1
sysctl -w net.ipv4.conf.all.rp_filter=0
echo "net.ipv4.ip_forward = 1" >> /etc/sysctl.d/99-frr.conf
echo "net.ipv4.conf.all.rp_filter = 0" >> /etc/sysctl.d/99-frr.conf

# FRR configuration
cat > /etc/frr/frr.conf <<FRRCONF
frr version 9.1
frr defaults traditional
hostname frr-stitch
log syslog informational
service integrated-vtysh-config

ip forwarding

! Blue VRF BGP
router bgp 64513 vrf blue-net
 bgp router-id ${BLUE_FRR_IP}
 no bgp ebgp-requires-policy
 neighbor ${BLUE_OCP_IP} remote-as 64512
 !
 address-family ipv4 unicast
  neighbor ${BLUE_OCP_IP} activate
  import vrf default
  import vrf route-map ALLOW-ALL
 exit-address-family
exit

! Red VRF BGP
router bgp 64513 vrf red-net
 bgp router-id ${RED_FRR_IP}
 no bgp ebgp-requires-policy
 neighbor ${RED_OCP_IP} remote-as 64512
 !
 address-family ipv4 unicast
  neighbor ${RED_OCP_IP} activate
  import vrf default
  import vrf route-map ALLOW-ALL
 exit-address-family
exit

! Default VRF — leaks tenant routes in for downstream advertisement
router bgp 64513
 bgp router-id ${BLUE_FRR_IP}
 no bgp ebgp-requires-policy
 !
 address-family ipv4 unicast
  import vrf blue-net
  import vrf red-net
  import vrf route-map ALLOW-ALL
 exit-address-family
exit

route-map ALLOW-ALL permit 10
exit

FRRCONF

systemctl enable frr
systemctl restart frr
USERDATA
)

  FRR_INSTANCE_ID=$(aws ec2 run-instances --region "$REGION" \
    --image-id "$FRR_AMI" \
    --instance-type t3.small \
    --subnet-id "$FRR_SUBNET_ID" \
    --security-group-ids "$FRR_SG_ID" \
    --key-name "$KEY_NAME" \
    --associate-public-ip-address \
    --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=udn-demo-frr-stitch},{Key=$TAG_KEY,Value=$TAG_VAL}]" \
    --user-data "$FRR_USERDATA" \
    --query 'Instances[0].InstanceId' --output text)

  echo "  Created: $FRR_INSTANCE_ID"
  echo "  Waiting for instance to be running..."
  aws ec2 wait instance-running --region "$REGION" --instance-ids "$FRR_INSTANCE_ID"

  # Disable source/dest check on primary ENI
  FRR_PRIMARY_ENI=$(aws ec2 describe-instances --region "$REGION" \
    --instance-ids "$FRR_INSTANCE_ID" \
    --query 'Reservations[0].Instances[0].NetworkInterfaces[0].NetworkInterfaceId' --output text)
  aws ec2 modify-network-interface-attribute --region "$REGION" \
    --network-interface-id "$FRR_PRIMARY_ENI" \
    --no-source-dest-check > /dev/null

  echo "  Attaching tenant ENIs to FRR EC2..."
  attach_eni "$FRR_INSTANCE_ID" "$BLUE_FRR_ENI" 1
  attach_eni "$FRR_INSTANCE_ID" "$RED_FRR_ENI" 2
fi
echo ""

# --- Summary ---
FRR_PRIVATE_IP=$(aws ec2 describe-instances --region "$REGION" \
  --instance-ids "$FRR_INSTANCE_ID" \
  --query 'Reservations[0].Instances[0].PrivateIpAddress' --output text 2>/dev/null || echo "unknown")

FRR_PUBLIC_IP=$(aws ec2 describe-instances --region "$REGION" \
  --instance-ids "$FRR_INSTANCE_ID" \
  --query 'Reservations[0].Instances[0].PublicIpAddress' --output text 2>/dev/null || echo "none")

OCP_NODE_NAME=$(oc get nodes -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || echo "unknown")

echo "=============================================="
echo "  UDN Demo AWS Infrastructure Summary"
echo "=============================================="
echo ""
echo "  VPC:              $VPC_ID"
echo "  Blue transit:     $BLUE_SUBNET_ID ($BLUE_CIDR)"
echo "  Red transit:      $RED_SUBNET_ID ($RED_CIDR)"
echo ""
echo "  FRR EC2:          $FRR_INSTANCE_ID"
echo "    Private IP:     $FRR_PRIVATE_IP"
echo "    Public IP:      $FRR_PUBLIC_IP"
echo "    SSH key:        $KEY_FILE"
echo ""
echo "  OCP node:         $OCP_INSTANCE_ID"
echo ""
echo "  Blue ENIs:"
echo "    OCP node:  $BLUE_OCP_ENI ($BLUE_OCP_IP)"
echo "    FRR EC2:   $BLUE_FRR_ENI ($BLUE_FRR_IP)"
echo "  Red ENIs:"
echo "    OCP node:  $RED_OCP_ENI ($RED_OCP_IP)"
echo "    FRR EC2:   $RED_FRR_ENI ($RED_FRR_IP)"
echo ""
echo "=============================================="
echo "  SSH ACCESS"
echo "=============================================="
echo ""
echo "  ssh -i $KEY_FILE $SSH_USER@$FRR_PUBLIC_IP"
echo ""
echo "  Once connected, verify FRR is running:"
echo "    sudo vtysh -c 'show bgp summary'"
echo ""
echo "=============================================="
echo "  NEXT STEPS"
echo "=============================================="
echo ""
echo "  1. SSH into the FRR EC2 and assign the tenant ENI IPs to their VRFs:"
echo "     (user-data handles VRF creation; you may need to manually"
echo "      assign IPs to the secondary ENIs once they appear as"
echo "      eth1/eth2 or ens6/ens7 on the instance)"
echo ""
echo "     sudo ip link set <blue-eni-iface> master blue-net"
echo "     sudo ip addr add $BLUE_FRR_IP/28 dev <blue-eni-iface>"
echo "     sudo ip link set <blue-eni-iface> up"
echo "     sudo ip link set <red-eni-iface> master red-net"
echo "     sudo ip addr add $RED_FRR_IP/28 dev <red-eni-iface>"
echo "     sudo ip link set <red-eni-iface> up"
echo ""
echo "  2. Update the Argo manifests with the OCP node hostname:"
echo "     OCP node hostname: $OCP_NODE_NAME"
echo "     Files to update (replace REPLACE_WITH_NODE_HOSTNAME):"
echo "       - manifests/blue/nncp.yaml"
echo "       - manifests/blue/frrconfiguration.yaml"
echo "       - manifests/red/nncp.yaml"
echo "       - manifests/red/frrconfiguration.yaml"
echo ""
echo "  3. Check ENI interface names on the OCP node:"
echo "     oc debug node/$OCP_NODE_NAME -- chroot /host ip link"
echo "     Update manifests/blue/nncp.yaml and manifests/red/nncp.yaml"
echo "     with the correct interface names (ens6, ens7, eth1, eth2, etc.)"
echo ""
echo "  4. Deploy the Argo application:"
echo "     oc apply -f ${SCRIPT_DIR}/application.yaml"
