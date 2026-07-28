# HCP Demo — Hosted Control Planes with KubeVirt Workers and UDN

Deploys an OpenShift **Hosted Control Plane (HCP)** on the hub cluster using
ACM/MCE, with **KubeVirt virtual machines** as worker nodes and a
**User-Defined Network** providing Layer 2 isolation for the hosted cluster's
data plane. The control plane runs as pods on the hub; workers are OCP-Virt VMs
that join the hosted cluster as regular Nodes.

## Architecture

```
Hub cluster (management)
├── openshift-cnv           CNV operator + HyperConverged
├── local-cluster            hypershift-addon ManagedClusterAddOn
│
├── clusters                 HostedCluster + NodePool CRs
│
└── clusters-hcp-demo        (auto-adopted, pre-created with UDN label)
    ├── UDN: hcp-worker-udn  Layer 2 primary network (10.200.0.0/16)
    ├── Control plane pods    etcd, kube-apiserver, openshift-apiserver, ...
    ├── VM: hcp-demo-0        KubeVirt worker node (4 vCPU, 8Gi, 64Gi disk)
    └── VM: hcp-demo-1        KubeVirt worker node (4 vCPU, 8Gi, 64Gi disk)

Guest cluster (hcp-demo)
├── Node: hcp-demo-0          Ready
└── Node: hcp-demo-1          Ready
```

All VMs and control plane pods in `clusters-hcp-demo` use the UDN as their
primary network interface. The default OVN cluster network remains available as
a secondary interface for hub infrastructure connectivity (DNS, API, etc.).

## Sync-Wave Ordering

| Wave | Resource | File |
|------|----------|------|
| -5 | CNV operator (Namespace, OperatorGroup, Subscription) | `operators/cnv/` |
| -3 | MultiClusterHub patch (cnv-mtv-integrations) | `multiclusterhub-patch.yaml` |
| -3 | hypershift-addon ManagedClusterAddOn | `hcp/hypershift-addon.yaml` |
| -1 | HyperConverged CR | `hyperconverged.yaml` |
| 0 | Namespaces (`clusters`, `clusters-hcp-demo`), Secrets, UDN | `hcp/namespace.yaml`, `hcp/udn.yaml` |
| 1 | HostedCluster | `hcp/hostedcluster.yaml` |
| 2 | NodePool (2 KubeVirt VMs) | `hcp/nodepool.yaml` |

## Prerequisites

- **ACM / MCE** installed on the hub cluster (handled by the companion
  `AWS-Open-OCP` repo)
- **Bare-metal or nested-virt capable nodes** — AWS metal instances, or
  c8i/m8i/r8i instances with nested virtualization enabled via `virt-enable.sh`
- **`gp3-csi` StorageClass** available (default on AWS OpenShift)
- **OpenShift pull secret** — download from
  https://console.redhat.com/openshift/install/pull-secret
- **Hub cluster sizing** — at least 3 worker nodes with 16+ cores and 64+ GiB
  RAM each (the hosted cluster control plane + 2 worker VMs consume significant
  resources)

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

### 3. Run the setup script

The setup script generates secrets and auto-detects the hub cluster's base
domain (requires `oc` to be logged in):

```bash
./setup-hcp-secrets.sh ~/pull-secret.json
```

This does three things:
- Generates `manifests/hcp/pull-secret.yaml` — OpenShift pull secret (gitignored)
- Generates `manifests/hcp/etcd-encryption-secret.yaml` — random etcd key (gitignored)
- Updates `manifests/hcp/hostedcluster.yaml` with the hub's base domain

### 4. Apply secrets to the cluster

Secrets are managed out-of-band from GitOps. Apply them before deploying:

```bash
oc create namespace clusters --dry-run=client -o yaml | oc apply -f -
oc apply -f manifests/hcp/pull-secret.yaml
oc apply -f manifests/hcp/etcd-encryption-secret.yaml
```

### 5. Update the release image (optional)

The default release image in `hostedcluster.yaml` and `nodepool.yaml` is
`4.20.29-x86_64`. To use a different version, update both files to the same
release image. Find available images at:

```bash
oc adm release info quay.io/openshift-release-dev/ocp-release:4.20.29-x86_64
```

### 6. Deploy the Argo CD application

```bash
oc apply -f application.yaml
```

Argo CD syncs everything automatically. The full deployment takes 15–30 minutes:
the CNV operator installs first, then HyperShift enables, and finally the
HostedCluster and NodePool create the control plane pods and worker VMs.

### 7. Fix the apps DNS wildcard record

The HyperShift DNS operator creates a `*.apps.hcp-demo.<baseDomain>` wildcard
DNS record in both the public and private Route53 zones, but points it at the
private-router LB (which only handles API/OAuth/ignition/konnectivity traffic).
App routes (console, monitoring, user workloads) must go through the management
cluster's default ingress router instead.

Run this as soon as the HostedCluster CR exists (it reads the base domain from
the CR, so it must be created first, but the cluster does not need to be fully
installed yet):

```bash
./fix-hcp-dns.sh
```

The script finds every Route53 zone (public and private) that contains the
wrong wildcard record and corrects it. It is idempotent — safe to re-run if
the HyperShift DNS operator overwrites the record.

Without this fix the hosted cluster will stay in `Partial` progress because the
console and ingress canary checks fail (traffic hits the kube-apiserver instead
of the ingress router, causing a TLS certificate mismatch).

## Validate

### CNV operator

```bash
oc get csv -n openshift-cnv | grep kubevirt
# STATUS should be "Succeeded"

oc get hyperconverged kubevirt-hyperconverged -n openshift-cnv -o jsonpath='{.status.conditions[?(@.type=="Available")].status}'
# Should print "True"
```

### HyperShift addon

```bash
oc get managedclusteraddon hypershift-addon -n local-cluster
# Should show Available = True
```

### HostedCluster

```bash
oc get hostedcluster hcp-demo -n clusters
# PROGRESS should eventually show "Completed"

oc get hostedcluster hcp-demo -n clusters -o jsonpath='{.status.conditions[?(@.type=="Available")].status}'
# Should print "True"
```

### NodePool and VMs

```bash
oc get nodepool hcp-demo -n clusters
# REPLICAS / READY should both be 2

oc get vm -n clusters-hcp-demo
# Should show 2 VMs in "Running" status
```

### UDN

```bash
oc get userdefinednetwork hcp-worker-udn -n clusters-hcp-demo
# Should exist and be Ready
```

### Guest cluster access

```bash
# Extract the guest cluster kubeconfig
oc get secret -n clusters hcp-demo-admin-kubeconfig -o jsonpath='{.data.kubeconfig}' | base64 -d > /tmp/hcp-demo-kubeconfig

# Verify guest cluster nodes
oc --kubeconfig=/tmp/hcp-demo-kubeconfig get nodes
# Should show 2 nodes in Ready status

# Verify guest cluster is functional
oc --kubeconfig=/tmp/hcp-demo-kubeconfig get clusterversion
```

## Access the Hosted Cluster

The hosted cluster API server is exposed via a Route on the hub cluster:

```bash
# API server URL
oc get hostedcluster hcp-demo -n clusters -o jsonpath='{.status.controlPlaneEndpoint.host}'

# Console URL (once console operator is ready in the guest)
oc --kubeconfig=/tmp/hcp-demo-kubeconfig get route console -n openshift-console -o jsonpath='{.spec.host}'
```

You can also access the hosted cluster through the ACM console — it appears as
a managed cluster under the hub.

## Troubleshooting

### HostedCluster stuck in Partial

Check the HostedCluster conditions for details:

```bash
oc get hostedcluster hcp-demo -n clusters -o jsonpath='{.status.conditions}' | python3 -m json.tool
```

Common causes:
- **DNS wildcard pointing to wrong LB** — if the console operator reports a TLS
  certificate mismatch (`CN=kubernetes` instead of `CN=openshift-ingress`), run
  `./fix-hcp-dns.sh` (see Deploy step 7)
- Pull secret is invalid or missing
- etcd encryption key is missing
- CNV operator not fully ready (HyperConverged not Available)
- Insufficient hub cluster resources

### NodePool replicas not ready

Check the NodePool conditions and KubeVirt VM status:

```bash
oc get nodepool hcp-demo -n clusters -o jsonpath='{.status.conditions}' | python3 -m json.tool
oc get vm -n clusters-hcp-demo
oc get vmi -n clusters-hcp-demo
```

If VMs are not scheduling, check for resource constraints:

```bash
oc describe vm -n clusters-hcp-demo
```

### UDN issues

If the UDN is not ready or VMs are not getting UDN interfaces:

```bash
oc get userdefinednetwork -n clusters-hcp-demo -o yaml
oc get net-attach-def -n clusters-hcp-demo
```

Ensure the `clusters-hcp-demo` namespace has the
`k8s.ovn.org/primary-user-defined-network` label:

```bash
oc get namespace clusters-hcp-demo -o jsonpath='{.metadata.labels}'
```

### UDN breaking control plane pods

If control plane pods in `clusters-hcp-demo` cannot reach hub services (DNS,
kube-apiserver), the primary UDN may be interfering with infrastructure
connectivity. As a fallback, remove the primary UDN and label:

```bash
oc delete userdefinednetwork hcp-worker-udn -n clusters-hcp-demo
oc label namespace clusters-hcp-demo k8s.ovn.org/primary-user-defined-network-
```

Then restart the control plane pods. The hosted cluster will function on the
default pod network without UDN isolation.

### Argo sync errors for CRDs

`SkipDryRunOnMissingResource=true` handles CRDs that do not exist yet (e.g.,
HostedCluster, UserDefinedNetwork). Argo will retry on subsequent sync cycles
once the operator installs the CRDs. Allow 5–10 minutes for the first full sync.

## Tear Down

```bash
oc delete -f application.yaml
```

Argo prunes all managed resources. The KubeVirt VMs, HostedCluster, UDN, and
operators are removed. The `clusters` and `clusters-hcp-demo` namespaces are
cleaned up.

> **Note:** If the HostedCluster gets stuck during deletion, you may need to
> remove its finalizers manually:
> ```bash
> oc patch hostedcluster hcp-demo -n clusters --type=json -p '[{"op":"remove","path":"/metadata/finalizers"}]'
> ```
