#!/usr/bin/env bash
#
# Enable nested virtualization on all worker EC2 instances in an OpenShift cluster.
# Requires: oc (logged in), aws cli, python3 with boto3.
#
# The AWS CLI does not yet expose the NestedVirtualization parameter,
# so this script uses boto3 via modify_instance_cpu_options.
#
# Usage:
#   export KUBECONFIG=/path/to/kubeconfig
#   ./virt-enable.sh                  # auto-detects region from cluster
#   ./virt-enable.sh us-west-2        # explicit region override

set -euo pipefail

REGION="${1:-}"

if ! command -v oc &>/dev/null; then
  echo "Error: oc CLI not found" >&2; exit 1
fi
if ! python3 -c "import boto3" &>/dev/null; then
  echo "Error: python3 boto3 module not found (pip install boto3)" >&2; exit 1
fi

INFRA_NAME=$(oc get infrastructure cluster -o jsonpath='{.status.infrastructureName}')
if [[ -z "$INFRA_NAME" ]]; then
  echo "Error: could not determine cluster infrastructure name" >&2; exit 1
fi

if [[ -z "$REGION" ]]; then
  REGION=$(oc get infrastructure cluster -o jsonpath='{.status.platformStatus.aws.region}')
fi
echo "Cluster: $INFRA_NAME  Region: $REGION"

INSTANCE_IDS=$(aws ec2 describe-instances \
  --region "$REGION" \
  --filters \
    "Name=tag:kubernetes.io/cluster/${INFRA_NAME},Values=owned" \
    "Name=tag:Name,Values=*worker*" \
    "Name=instance-state-name,Values=running" \
  --query 'Reservations[].Instances[].InstanceId' \
  --output text)

if [[ -z "$INSTANCE_IDS" ]]; then
  echo "No running worker instances found" >&2; exit 1
fi

COUNT=$(echo "$INSTANCE_IDS" | wc -w)
echo "Found $COUNT worker instance(s): $INSTANCE_IDS"
echo ""

for INSTANCE_ID in $INSTANCE_IDS; do
  CURRENT=$(python3 -c "
import boto3, json
ec2 = boto3.client('ec2', region_name='$REGION')
r = ec2.describe_instances(InstanceIds=['$INSTANCE_ID'])
inst = r['Reservations'][0]['Instances'][0]
cpu = inst.get('CpuOptions', {})
print(cpu.get('NestedVirtualization', 'disabled'))
")

  if [[ "$CURRENT" == "enabled" ]]; then
    echo "[$INSTANCE_ID] nested virtualization already enabled — skipping"
    continue
  fi

  CORES=$(python3 -c "
import boto3
ec2 = boto3.client('ec2', region_name='$REGION')
r = ec2.describe_instances(InstanceIds=['$INSTANCE_ID'])
cpu = r['Reservations'][0]['Instances'][0]['CpuOptions']
print(cpu['CoreCount'], cpu['ThreadsPerCore'])
")
  CORE_COUNT=$(echo "$CORES" | awk '{print $1}')
  THREADS_PER_CORE=$(echo "$CORES" | awk '{print $2}')

  echo "[$INSTANCE_ID] stopping instance..."
  aws ec2 stop-instances --instance-ids "$INSTANCE_ID" --region "$REGION" --output text > /dev/null
  aws ec2 wait instance-stopped --instance-ids "$INSTANCE_ID" --region "$REGION"

  echo "[$INSTANCE_ID] enabling nested virtualization (cores=$CORE_COUNT threads=$THREADS_PER_CORE)..."
  python3 -c "
import boto3
ec2 = boto3.client('ec2', region_name='$REGION')
ec2.modify_instance_cpu_options(
    InstanceId='$INSTANCE_ID',
    CoreCount=$CORE_COUNT,
    ThreadsPerCore=$THREADS_PER_CORE,
    NestedVirtualization='enabled')
print('OK')
"

  echo "[$INSTANCE_ID] starting instance..."
  aws ec2 start-instances --instance-ids "$INSTANCE_ID" --region "$REGION" --output text > /dev/null
  aws ec2 wait instance-running --instance-ids "$INSTANCE_ID" --region "$REGION"
  echo "[$INSTANCE_ID] done"
  echo ""
done

echo "All workers updated. Waiting for nodes to rejoin the cluster..."
oc wait nodes --selector=node-role.kubernetes.io/worker --for=condition=Ready --timeout=300s
echo ""
echo "Verifying /dev/kvm on worker nodes..."
for NODE in $(oc get nodes --selector=node-role.kubernetes.io/worker -o jsonpath='{.items[*].metadata.name}'); do
  KVM=$(oc debug "node/$NODE" -- chroot /host ls /dev/kvm 2>&1 | grep -c "/dev/kvm" || true)
  if [[ "$KVM" -ge 1 ]]; then
    echo "  $NODE: /dev/kvm present"
  else
    echo "  $NODE: /dev/kvm NOT found"
  fi
done
