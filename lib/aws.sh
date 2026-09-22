#!/usr/bin/env bash
# Shared AWS operations — nested virt, region detection.

enable_nested_virt() {
  local region=${1:-$AWS_REGION}
  local infra=${2:-$INFRA_NAME}

  if [[ -z "$region" || -z "$infra" ]]; then
    err "enable_nested_virt requires region and infra name"
    return 1
  fi

  info "Checking worker instances for nested virtualization..."

  local instance_ids
  instance_ids=$(aws ec2 describe-instances \
    --region "$region" \
    --filters \
      "Name=tag:kubernetes.io/cluster/${infra},Values=owned" \
      "Name=tag:Name,Values=*worker*" \
      "Name=instance-state-name,Values=running" \
    --query 'Reservations[].Instances[].InstanceId' \
    --output text)

  if [[ -z "$instance_ids" ]]; then
    warn "No running worker instances found"
    return 0
  fi

  local count
  count=$(echo "$instance_ids" | wc -w)
  info "Found ${count} worker instance(s): ${instance_ids}"

  local failed=0
  for instance_id in $instance_ids; do
    local instance_info
    instance_info=$(python3 -c "
import boto3
ec2 = boto3.client('ec2', region_name='$region')
r = ec2.describe_instances(InstanceIds=['$instance_id'])
inst = r['Reservations'][0]['Instances'][0]
cpu = inst.get('CpuOptions', {})
print(inst['InstanceType'])
print(cpu.get('NestedVirtualization', 'disabled'))
print(cpu.get('CoreCount', 0))
print(cpu.get('ThreadsPerCore', 1))
")
    local instance_type current core_count threads_per_core
    instance_type=$(echo "$instance_info" | sed -n '1p')
    current=$(echo "$instance_info" | sed -n '2p')
    core_count=$(echo "$instance_info" | sed -n '3p')
    threads_per_core=$(echo "$instance_info" | sed -n '4p')

    if [[ "$current" == "enabled" ]]; then
      info "[${instance_id}] ${instance_type} — nested virt already enabled"
      continue
    fi

    # Check instance family supports nested virt (Intel 4th+ gen: c8i, m8i, r8i, c7i, m7i, r7i, etc.)
    local family
    family=$(echo "$instance_type" | grep -oP '^[a-z]+[0-9]+[a-z]*')
    case "$family" in
      c7i*|m7i*|r7i*|c8i*|m8i*|r8i*|c7a*|m7a*|r7a*|hpc7a*)
        ;;
      *metal*)
        ;;
      *)
        err "[${instance_id}] ${instance_type} does not support nested virtualization"
        err "  Supported families: c7i, m7i, r7i, c8i, m8i, r8i, c7a, m7a, r7a, or metal instances"
        err "  Rebuild the cluster with a virt-capable profile (e.g. 'virt' or 'hcp-osp')"
        failed=1
        continue
        ;;
    esac

    info "[${instance_id}] ${instance_type} — stopping instance..."
    aws ec2 stop-instances --instance-ids "$instance_id" --region "$region" --output text > /dev/null
    aws ec2 wait instance-stopped --instance-ids "$instance_id" --region "$region"

    info "[${instance_id}] Enabling nested virtualization (cores=${core_count} threads=${threads_per_core})..."
    if ! python3 -c "
import boto3
ec2 = boto3.client('ec2', region_name='$region')
ec2.modify_instance_cpu_options(
    InstanceId='$instance_id',
    CoreCount=$core_count,
    ThreadsPerCore=$threads_per_core,
    NestedVirtualization='enabled')
print('OK')
"; then
      err "[${instance_id}] Failed to enable nested virtualization"
      info "[${instance_id}] Restarting instance..."
      aws ec2 start-instances --instance-ids "$instance_id" --region "$region" --output text > /dev/null
      failed=1
      continue
    fi

    info "[${instance_id}] Starting instance..."
    aws ec2 start-instances --instance-ids "$instance_id" --region "$region" --output text > /dev/null
    aws ec2 wait instance-running --instance-ids "$instance_id" --region "$region"
    info "[${instance_id}] Done"
  done

  if [[ "$failed" -eq 1 ]]; then
    err "Some instances could not be updated. See errors above."
    return 1
  fi

  info "Waiting for worker nodes to rejoin the cluster..."
  oc wait nodes --selector=node-role.kubernetes.io/worker --for=condition=Ready --timeout=300s

  info "Verifying /dev/kvm on worker nodes..."
  local node
  for node in $(oc get nodes --selector=node-role.kubernetes.io/worker -o jsonpath='{.items[*].metadata.name}'); do
    local kvm
    kvm=$(oc debug "node/$node" -- chroot /host ls /dev/kvm 2>&1 | grep -c "/dev/kvm" || true)
    if [[ "$kvm" -ge 1 ]]; then
      info "  ${node}: /dev/kvm present"
    else
      warn "  ${node}: /dev/kvm NOT found"
    fi
  done
}
