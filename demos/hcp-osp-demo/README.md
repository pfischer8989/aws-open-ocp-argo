# HCP-OSP Demo — Dual RHOSO 18 on Hosted Control Planes

Deploys two independent **Red Hat OpenStack Services on OpenShift (RHOSO) 18**
control planes, each running on its own **Hosted Control Plane (HCP)** cluster
with **KubeVirt virtual machines** as worker nodes. Compute is provided by
**EDPM nodes** running on bare EC2 instances (no nested virtualization for
compute). The hub cluster runs on OpenShift with ACM/MCE managing the HCP
clusters via Argo CD.

## Architecture

```
Hub cluster (management, OCP 4.22)
├── openshift-cnv              CNV operator + HyperConverged
├── nmstate                    NMState operator (bridge config on hub workers)
├── local-cluster              hypershift-addon ManagedClusterAddOn
├── clusters                   HostedCluster + NodePool CRs
│
├── clusters-hcp-osp-1         HCP cluster 1
│   ├── Control plane pods     etcd, kube-apiserver, openshift-apiserver, ...
│   ├── VM: hcp-osp-1-*        3x KubeVirt worker nodes (8 vCPU, 32Gi, 120Gi disk)
│   └── 4 bridge networks      br-ctlplane, br-intapi, br-storage, br-tenant
│
└── clusters-hcp-osp-2         HCP cluster 2 (same layout)

Guest cluster: hcp-osp-1 (OCP 4.18)         Guest cluster: hcp-osp-2 (OCP 4.18)
├── OpenStackControlPlane                    ├── OpenStackControlPlane
├── MetalLB (VIPs on bridge networks)        ├── MetalLB (VIPs on bridge networks)
└── DataPlaneNodeSet (2 EDPM nodes)          └── DataPlaneNodeSet (2 EDPM nodes)

AWS EC2 EDPM compute nodes (RHEL 9.4)
├── edpm-osp-1-0, edpm-osp-1-1   (AZ a, subnets 10.0.210-213.x)
└── edpm-osp-2-0, edpm-osp-2-1   (AZ b, subnets 10.0.220-223.x)
```

## Sync-Wave Ordering (Hub Manifests)

| Wave | Resource | Path |
|------|----------|------|
| -5 | CNV operator (Namespace, OperatorGroup, Subscription) | `operators/cnv/` |
| -5 | NMState operator | `operators/nmstate/` |
| -3 | MultiClusterHub patch (cnv-mtv-integrations) | `multiclusterhub-patch.yaml` |
| -3 | hypershift-addon ManagedClusterAddOn | `shared/hypershift-addon.yaml` |
| -1 | HyperConverged CR | `hyperconverged.yaml` |
| 0 | Namespaces, NetworkPolicies, NADs, MachineConfig | `shared/`, `hcp-osp-{1,2}/` |
| 1 | HostedCluster CRs | `hcp-osp-{1,2}/hostedcluster.yaml` |
| 2 | NodePool CRs (3 KubeVirt VMs each) | `hcp-osp-{1,2}/nodepool.yaml` |

## Prerequisites

- **ACM / MCE** installed on the hub cluster (handled by the companion
  `AWS-Open-OCP` repo)
- **Bare-metal or nested-virt capable nodes** — AWS metal instances, or
  c8i/m8i/r8i instances with nested virtualization enabled via `virt-enable.sh`
- **`gp3-csi` StorageClass** available (default on AWS OpenShift)
- **OpenShift pull secret** — download from
  https://console.redhat.com/openshift/install/pull-secret
- **AWS CLI** configured with credentials (for EDPM node provisioning)
- **RHSM credentials** — activation key and org ID for EDPM node registration
- **Hub cluster sizing** — at least 5 worker nodes with 16+ cores and 64+ GiB
  RAM each (two hosted cluster control planes + 6 worker VMs)

## Deploy

### 1. Enable nested virtualization (AWS only)

Skip this step if running on bare-metal or metal EC2 instances.

```bash
./virt-enable.sh          # optional: ./virt-enable.sh us-east-2
```

### 2. Enable wildcard ingress

The hosted cluster API and apps are exposed through the hub's default ingress
via `baseDomainPassthrough`. This requires wildcard routes:

```bash
oc patch ingresscontroller -n openshift-ingress-operator default \
  --type=json -p '[{"op":"add","path":"/spec/routeAdmission","value":{"wildcardPolicy":"WildcardsAllowed"}}]'
```

### 3. Generate secrets and patch manifests

Generates pull secrets and etcd encryption keys for both clusters, and patches
the HostedCluster manifests with the hub's base domain (requires `oc` to be
logged in):

```bash
./setup-hcp-secrets.sh ~/pull-secret.json
```

This creates (for each cluster):
- `manifests/hcp-osp-{1,2}/pull-secret.yaml` (gitignored)
- `manifests/hcp-osp-{1,2}/etcd-encryption-secret.yaml` (gitignored)
- Updates `hostedcluster.yaml` with the hub's base domain

### 4. Provision EDPM infrastructure

Creates all AWS networking and compute resources for the EDPM nodes. This also
patches the NodePool manifests with the correct AZ values and applies NMState
bridge configurations on the hub workers.

**Run this before deploying the Argo CD application** — the NodePools need
valid AZ values and the bridge networks must be in place for the KubeVirt VMs.

```bash
./setup-edpm-nodes.sh
```

This:
- Groups hub workers by AZ and assigns one AZ per OSP cluster
- Creates 8 subnets (4 per cluster: ctlplane, internalapi, storage, tenant)
- Sets up NAT gateway routing for ctlplane subnets
- Launches 4 RHEL 9.4 EC2 instances (2 per cluster) as EDPM compute nodes
- Creates additional ENIs on EDPM nodes and hub workers
- Applies NMState NNCPs on hub workers to create bridge interfaces
- Writes `.az-config` with the selected AZ values

### 5. Apply secrets to the cluster

Secrets are managed out-of-band from GitOps. Apply them before deploying:

```bash
oc create namespace clusters --dry-run=client -o yaml | oc apply -f -
oc apply -f manifests/hcp-osp-1/pull-secret.yaml
oc apply -f manifests/hcp-osp-1/etcd-encryption-secret.yaml
oc apply -f manifests/hcp-osp-2/pull-secret.yaml
oc apply -f manifests/hcp-osp-2/etcd-encryption-secret.yaml
```

### 6. Commit and push manifest changes

The setup scripts patch `hostedcluster.yaml` and `nodepool.yaml` with
cluster-specific values. Commit and push so Argo CD picks them up:

```bash
git add manifests/
git commit -m "patch manifests for current hub cluster"
git push
```

### 7. Deploy the Argo CD application

```bash
oc apply -f application.yaml
```

Argo CD syncs everything automatically. The full deployment takes 15-30
minutes: the CNV and NMState operators install first, then HyperShift enables,
and finally the HostedCluster and NodePool CRs create the control plane pods
and worker VMs.

### 8. Fix the apps DNS wildcard records

Run this as soon as the HostedCluster CRs exist (the clusters do not need to
be fully installed yet):

```bash
./fix-hcp-dns.sh
```

The HyperShift DNS operator creates `*.apps.hcp-osp-{1,2}.<baseDomain>`
wildcard DNS records pointing at the private-router LB, but app traffic
(console, monitoring, user routes) must go through the management cluster's
default ingress router. This script corrects the records in all matching
Route53 zones.

It is idempotent — safe to re-run if the HyperShift DNS operator overwrites
the records. Without this fix the hosted clusters will stay in `Partial`
progress.

### 9. Deploy RHOSO 18

Wait for both HCP clusters to show `Available: True`:

```bash
oc get hostedclusters -n clusters
```

Then deploy the OpenStack control planes:

```bash
./deploy-osp.sh
```

This installs cert-manager, MetalLB, and the openstack-operator into each
guest cluster, creates secrets, applies network configuration, and deploys the
OpenStackControlPlane and DataPlaneNodeSet CRs.

### 10. Deploy the EDPM dataplane

Wait for the OpenStack control planes to reach Ready status (deploy-osp.sh
waits for this), then trigger the Ansible-driven dataplane deployment:

```bash
./deploy-osp-dataplane.sh
```

This creates an OpenStackDataPlaneDeployment CR in each guest cluster, which
runs Ansible against the EDPM compute nodes to configure them as Nova compute
hosts (15-30 minutes per cluster).

## Validate

### CNV operator

```bash
oc get csv -n openshift-cnv | grep kubevirt
# STATUS should be "Succeeded"

oc get hyperconverged kubevirt-hyperconverged -n openshift-cnv \
  -o jsonpath='{.status.conditions[?(@.type=="Available")].status}'
# Should print "True"
```

### HyperShift addon

```bash
oc get managedclusteraddon hypershift-addon -n local-cluster
# Should show Available = True
```

### HostedClusters

```bash
oc get hostedclusters -n clusters
# PROGRESS should eventually show "Completed" for both

oc get nodepools -n clusters
# DESIRED and CURRENT should both be 3 for each
```

### KubeVirt VMs

```bash
oc get vm -n clusters-hcp-osp-1
oc get vm -n clusters-hcp-osp-2
# Should show 3 VMs each in "Running" status
```

### Guest cluster access

```bash
# Extract guest cluster kubeconfigs
oc get secret hcp-osp-1-admin-kubeconfig -n clusters \
  -o jsonpath='{.data.kubeconfig}' | base64 -d > /tmp/hcp-osp-1.kubeconfig
oc get secret hcp-osp-2-admin-kubeconfig -n clusters \
  -o jsonpath='{.data.kubeconfig}' | base64 -d > /tmp/hcp-osp-2.kubeconfig

# Verify nodes
oc --kubeconfig=/tmp/hcp-osp-1.kubeconfig get nodes
oc --kubeconfig=/tmp/hcp-osp-2.kubeconfig get nodes
# Should show 3 nodes each in Ready status
```

### OpenStack control planes

```bash
oc --kubeconfig=/tmp/hcp-osp-1.kubeconfig get openstackcontrolplane -n openstack
oc --kubeconfig=/tmp/hcp-osp-2.kubeconfig get openstackcontrolplane -n openstack
# Should show Ready = True
```

## Troubleshooting

### HostedCluster stuck in Partial

Check the HostedCluster conditions:

```bash
oc get hostedcluster hcp-osp-1 -n clusters \
  -o jsonpath='{.status.conditions}' | python3 -m json.tool
```

Common causes:
- **DNS wildcard pointing to wrong LB** — run `./fix-hcp-dns.sh`
- Pull secret is invalid or missing
- etcd encryption key is missing
- CNV operator not fully ready (HyperConverged not Available)
- Insufficient hub cluster resources

### VMs stuck in ErrorUnschedulable

Check the NodePool node selector:

```bash
oc get nodepool hcp-osp-1 -n clusters \
  -o jsonpath='{.spec.platform.kubevirt.nodeSelector}'
```

If it shows `REPLACE_AZ`, the `setup-edpm-nodes.sh` script has not been run
or the patched manifests were not committed/pushed.

### NodePool replicas not ready

Check the NodePool conditions and KubeVirt VM status:

```bash
oc get nodepool hcp-osp-1 -n clusters \
  -o jsonpath='{.status.conditions}' | python3 -m json.tool
oc get vm -n clusters-hcp-osp-1
oc get vmi -n clusters-hcp-osp-1
```

### Argo sync errors for CRDs

`SkipDryRunOnMissingResource=true` handles CRDs that do not exist yet (e.g.,
HostedCluster). Argo will retry on subsequent sync cycles once the operator
installs the CRDs. Allow 5-10 minutes for the first full sync.

### Argo duplicate resource error

If kustomize reports a duplicate resource ID, ensure shared resources (like
`osp-bridges-machineconfig`) are only included once via the `shared/`
directory, not duplicated across `hcp-osp-1/` and `hcp-osp-2/`.

## Tear Down

```bash
# Remove OpenStack deployments (from guest clusters)
# deploy-osp.sh resources are not managed by Argo, so delete manually:
oc --kubeconfig=/tmp/hcp-osp-1.kubeconfig delete openstackcontrolplane --all -n openstack
oc --kubeconfig=/tmp/hcp-osp-2.kubeconfig delete openstackcontrolplane --all -n openstack

# Remove Argo-managed hub resources (HostedClusters, operators, etc.)
oc delete -f application.yaml

# Clean up EDPM AWS resources
# setup-edpm-nodes.sh tags all resources with hcp-osp-demo=true for cleanup
```

Argo prunes all managed resources. The KubeVirt VMs, HostedClusters, and
operators are removed.

> **Note:** If a HostedCluster gets stuck during deletion, you may need to
> remove its finalizers manually:
> ```bash
> oc patch hostedcluster hcp-osp-1 -n clusters --type=json \
>   -p '[{"op":"remove","path":"/metadata/finalizers"}]'
> ```
