# udn-demo

OpenShift User-Defined Networking on AWS — three scenarios demonstrating
namespace-scoped UDN self-service and multi-tenant VRF-Lite isolation,
driven by Argo CD. Adapted from the
[udn-demos](https://gitlab.jinkit.com/public-repos/docs/udn-demos)
reference repo for AWS VPC networking (ENIs instead of VLAN
sub-interfaces, pods only — no OCP Virtualization).

## What this demo includes

| Scenario | Name | What it proves |
|----------|------|----------------|
| 1 — UDN | Project-owner self-service | A namespace owner creates a private L2 network without cluster-admin involvement. No BGP, no VRF. |
| 2 — Blue | L2 CUDN VRF-Lite | A tenant network in its own VRF, BGP-advertised through an FRR stitch EC2 instance. Founding proof of single-interface VRF-Lite on AWS. |
| 3 — Red | L2 CUDN VRF-Lite (multi-tenant) | Identical shape to blue on a different subnet/VRF. Blue + red together prove cross-tenant isolation on the same node. |

The **demo-gold moment** is the cross-tenant ping test: `blue-pod-01`
pings `red-pod-01` and gets 100% loss — same node, real isolation.

## Architecture

```
                    VPC (from AWS-Open-OCP install)
                    ┌──────────────────────────────────────────────┐
                    │                                              │
                    │  Cluster subnet (existing)                   │
                    │    OCP node eth0 ── control plane + default  │
                    │                                              │
                    │  Blue transit subnet  10.0.200.0/28         │
  OCP node ────────│    OCP ENI (ens6) ←── per-VRF eBGP ──→ FRR   │──── FRR EC2
                    │    VRF: blue-net        AS 64512 ↔ 64513     │     (Fedora)
                    │                                              │
                    │  Red transit subnet   10.0.202.0/28         │
                    │    OCP ENI (ens7) ←── per-VRF eBGP ──→ FRR   │
                    │    VRF: red-net                               │
                    │                                              │
                    └──────────────────────────────────────────────┘

  UDN (Scenario 1): 192.168.200.0/24 — cluster-internal, no BGP
  Blue CUDN:        10.56.0.0/23     — BGP-advertised via blue-net VRF
  Red CUDN:         10.56.2.0/23     — BGP-advertised via red-net VRF
```

Transit subnets are derived from the VPC CIDR by `setup-aws.sh` (e.g.,
for a `10.0.0.0/16` VPC, blue gets `10.0.200.0/28` and red gets
`10.0.202.0/28`). On AWS, each tenant gets a dedicated VPC subnet and
ENI pair (one on the OCP node, one on the FRR EC2) instead of VLAN
sub-interfaces.
The ENI on the OCP node is enslaved to the OVN-K-created VRF via
NMState NNCP. The FRR EC2 instance leaks tenant routes between VRFs
for downstream reachability.

## Sync-wave ordering

Argo applies resources in wave order:

| Wave | What | Why |
|------|------|-----|
| -10 | Namespaces | Must exist first |
| -8 | UDN RBAC | Bind demo users |
| -6 | CUDNs + UDN | OVN-K creates VRFs |
| -4 | NNCPs | Enslave ENIs to VRFs |
| -3 | FRRConfigurations | Open BGP sessions |
| -1 | RouteAdvertisements | Publish prefixes |
| 0 | Pods | Network ready |

## Prerequisites

- **OpenShift 4.21+** with OVN-Kubernetes CNI (default)
- **kubernetes-nmstate operator** installed (OperatorHub)
- **AWS CLI** configured with credentials for VPC/EC2 operations
- **SSH key pair** in the target region (for FRR EC2 access)

No OpenShift Virtualization required — this demo is pods-only.

## Deploy

### 1. Cluster prerequisites

```sh
./demos/udn-demo/setup-cluster.sh
```

Patches the CNO for FRR + RouteAdvertisements + Local Gateway mode,
verifies operators, and prints the OCP node hostname you'll need.

### 2. AWS infrastructure

```sh
./demos/udn-demo/setup-aws.sh -k my-ec2-keypair
```

Creates VPC subnets, ENIs, security groups, and the FRR stitch EC2
instance. Prints a summary with all IPs and next steps.

### 3. Configure the FRR EC2

SSH into the FRR EC2 and assign the tenant ENI interfaces to their VRFs:

```sh
ssh fedora@<frr-ec2-private-ip>

# Identify the secondary ENIs (ip link will show them)
# Assign to VRFs:
sudo ip link set <blue-eni-iface> master blue-net
sudo ip addr add 10.0.200.4/28 dev <blue-eni-iface>
sudo ip link set <blue-eni-iface> up

sudo ip link set <red-eni-iface> master red-net
sudo ip addr add 10.0.202.4/28 dev <red-eni-iface>
sudo ip link set <red-eni-iface> up

# Verify FRR is running
sudo vtysh -c "show bgp summary"
```

### 4. Update manifests with node-specific values

The setup scripts print the values you need. Replace placeholders in:

- `manifests/blue/nncp.yaml` — node hostname, ENI interface name
- `manifests/blue/frrconfiguration.yaml` — node hostname
- `manifests/red/nncp.yaml` — node hostname, ENI interface name
- `manifests/red/frrconfiguration.yaml` — node hostname

Find ENI interface names on the OCP node:
```sh
oc debug node/<hostname> -- chroot /host ip link
```

### 5. Deploy the Argo application

```sh
oc apply -f demos/udn-demo/application.yaml
oc -n openshift-gitops get application udn-demo
```

Full convergence takes 2-5 minutes as Argo walks through the sync
waves.

## Validate

### All pods running

```sh
oc get pods -n project-udn-001
oc get pods -n project-blue
oc get pods -n project-red
```

### UDN internal connectivity

```sh
oc -n project-udn-001 exec udn-pod-01 -- ping -c3 \
  $(oc -n project-udn-001 get pod udn-pod-02 -o jsonpath='{.status.podIP}')
```

### Blue internal connectivity

```sh
oc -n project-blue exec blue-pod-01 -- ping -c3 \
  $(oc -n project-blue get pod blue-pod-02 -o jsonpath='{.status.podIP}')
```

### Red internal connectivity

```sh
oc -n project-red exec red-pod-01 -- ping -c3 \
  $(oc -n project-red get pod red-pod-02 -o jsonpath='{.status.podIP}')
```

### Cross-tenant isolation (the demo-gold test)

```sh
# Blue cannot reach red — expect 100% loss
oc -n project-blue exec blue-pod-01 -- \
  ping -c3 -W2 $(oc -n project-red get pod red-pod-01 -o jsonpath='{.status.podIP}')

# Red cannot reach blue — expect 100% loss
oc -n project-red exec red-pod-01 -- \
  ping -c3 -W2 $(oc -n project-blue get pod blue-pod-01 -o jsonpath='{.status.podIP}')

# Neither can reach UDN — expect 100% loss
oc -n project-blue exec blue-pod-01 -- \
  ping -c3 -W2 $(oc -n project-udn-001 get pod udn-pod-01 -o jsonpath='{.status.podIP}')
```

### BGP sessions

```sh
# Blue VRF session
oc -n openshift-frr-k8s exec ds/frr-k8s -c frr -- \
  vtysh -c "show bgp vrf blue-net summary"

# Red VRF session
oc -n openshift-frr-k8s exec ds/frr-k8s -c frr -- \
  vtysh -c "show bgp vrf red-net summary"

# Prefixes being advertised
oc -n openshift-frr-k8s exec ds/frr-k8s -c frr -- \
  vtysh -c "show bgp vrf blue-net ipv4"
# expect: 10.56.0.0/23
```

### FRR EC2 received routes

```sh
ssh fedora@<frr-ec2-ip> sudo vtysh -c "show bgp vrf blue-net summary"
# expect: peer 10.0.200.5 Established, PfxRcd=1

ssh fedora@<frr-ec2-ip> sudo vtysh -c "show ip route vrf blue-net bgp"
# expect: 10.56.0.0/23 via 10.0.200.5
```

## Tear down

### Demo resources (Argo handles cleanup)

```sh
oc delete -f demos/udn-demo/application.yaml
```

Argo prunes all synced resources (namespaces, CUDNs, NNCPs,
FRRConfigurations, RouteAdvertisements, pods).

### AWS infrastructure

```sh
# Terminate FRR EC2
aws ec2 terminate-instances --instance-ids <frr-instance-id>

# Detach and delete ENIs (wait for instance termination first)
# Delete security group, subnets
# All tagged with udn-demo=true for easy identification:
aws ec2 describe-subnets --filters "Name=tag:udn-demo,Values=true" \
  --query 'Subnets[].SubnetId'
```

## Troubleshooting

### NNCP stuck / ENI not enslaved to VRF

```sh
# Check NNCP status
oc get nncp
oc describe nncp blue-net-eni

# Verify the ENI interface exists on the node
oc debug node/<hostname> -- chroot /host ip link show ens6

# Verify the VRF exists (CUDN must be applied first)
oc debug node/<hostname> -- chroot /host ip -d link show blue-net
```

### BGP session not establishing

```sh
# Check frr-k8s logs
oc -n openshift-frr-k8s logs ds/frr-k8s -c frr --tail=50

# Verify the FRRConfiguration was picked up
oc -n openshift-frr-k8s get frrconfiguration

# Check security group allows TCP 179 between the ENIs
```

### Pods stuck in ContainerCreating

```sh
oc -n project-blue describe pod blue-pod-01
# Common cause: CUDN not ready yet. Check:
oc get clusteruserdefinednetwork blue-net -o jsonpath='{.status}'
```

## Reference

- [OVN-K User Defined Networks](https://ovn-kubernetes.io/features/user-defined-networks/user-defined-networks/)
- [OVN-K RouteAdvertisements](https://ovn-kubernetes.io/features/bgp-integration/route-advertisements/)
- [OKEP-5296 — BGP and VRF-Lite](https://ovn-kubernetes.io/okeps/okep-5296-bgp/)
- Source reference repo: `udn-demos-main` (6-scenario bare-metal demo set)
