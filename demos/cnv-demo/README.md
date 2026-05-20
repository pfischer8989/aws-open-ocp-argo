# cnv-demo

OpenShift Virtualization (CNV) — installs the `kubevirt-hyperconverged`
operator, activates the platform with a HyperConverged CR, and deploys a
sample Fedora VM using a containerdisk (no storage prerequisites). The VM
starts automatically and is accessible via the OpenShift console's
VirtualMachines view or `virtctl`.

Also enables ACM virtualization features:
- **cnv-mtv-integrations** — VM management UI, console proxy, and
  Migration Toolkit for Virtualization in the ACM console.
- **MultiCluster Observability** — Thanos-backed metrics with VM
  dashboards in Grafana (requires S3 bucket).

## Architecture

```
Argo CD syncs:
  1. CNV operator Subscription (openshift-cnv namespace)       sync-wave -5
  2. MultiClusterHub patch (enable cnv-mtv-integrations)       sync-wave -3
  3. Observability namespace + MultiClusterObservability CR     sync-wave -2/-1
  4. HyperConverged CR (activates KubeVirt + CDI + networking) sync-wave  0
  5. Fedora VM (containerdisk, ephemeral root disk)            sync-wave  1
```

## Prerequisites

- OpenShift cluster with bare-metal or virtualization-capable nodes
  (nested virt or bare metal). Standard AWS metal instance types
  (`m5.metal`, `m5zn.metal`, `c5.metal`, etc.) work. AWS `c8i`/`m8i`/`r8i`
  instances support nested virtualization when enabled (see `virt-enable.sh`).
- The `redhat-operators` CatalogSource available in `openshift-marketplace`
  (default on all OpenShift clusters).
- ACM (Advanced Cluster Management) installed on the cluster with a
  `MultiClusterHub` CR in `open-cluster-management`.

## Deploy

### 1. Set up observability S3 storage

The MultiClusterObservability CR requires a `thanos-object-storage`
secret to exist before it can reconcile. Run the setup script to create
the S3 bucket, IAM user, and secret:

```sh
./demos/cnv-demo/setup-observability-s3.sh -r us-west-2
```

Then create the namespace and apply the secret:

```sh
oc create namespace open-cluster-management-observability
oc apply -f demos/cnv-demo/manifests/observability/thanos-object-storage-secret.yaml
```

### 2. Enable nested virtualization (if using c8i/m8i/r8i instances)

```sh
./demos/cnv-demo/virt-enable.sh
```

### 3. Deploy the Argo application

```sh
oc apply -f demos/cnv-demo/application.yaml
oc -n openshift-gitops get application cnv-demo
```

The operator installs first (sync-wave -5), then ACM components are
patched (sync-wave -3), observability is set up (sync-wave -2/-1),
the HyperConverged CR activates the platform (sync-wave 0), and
finally the Fedora VM is created (sync-wave 1). Full convergence
takes 5-10 minutes depending on cluster size.

## Validate

```sh
# Operator installed and CSV succeeded
oc -n openshift-cnv get csv -l operators.coreos.com/kubevirt-hyperconverged.openshift-cnv

# HyperConverged CR is Available
oc -n openshift-cnv get hyperconverged kubevirt-hyperconverged \
  -o jsonpath='{.status.conditions[?(@.type=="Available")].status}'; echo

# virt-handler running on each schedulable node
oc -n openshift-cnv get pods -l kubevirt.io=virt-handler

# VM is running
oc -n virt-demo get vm fedora-demo
oc -n virt-demo get vmi fedora-demo

# ACM cnv-mtv-integrations enabled
oc get multiclusterhub multiclusterhub -n open-cluster-management \
  -o jsonpath='{.spec.overrides.components[?(@.name=="cnv-mtv-integrations")].enabled}'; echo

# Observability running
oc get multiclusterobservability observability
oc -n open-cluster-management-observability get pods
```

## Access the VM

**OpenShift console:**
Navigate to Virtualization > VirtualMachines, select the `virt-demo`
project, and click `fedora-demo`. Use the Console tab for VNC access.

**CLI (virtctl):**
```sh
# Install virtctl (if not already available)
oc -n openshift-cnv get ConsoleCLIDownload virtctl-clidownloads \
  -o jsonpath='{.spec.links[?(@.text=="Download virtctl for Linux x86_64")].href}'; echo

# SSH-style console access
virtctl -n virt-demo console fedora-demo
# Login: fedora / fedora

# VNC (opens a graphical viewer)
virtctl -n virt-demo vnc fedora-demo
```

## Troubleshooting

### HyperConverged CR stuck — not becoming Available

```sh
oc -n openshift-cnv get hyperconverged kubevirt-hyperconverged -o yaml \
  | grep -A5 conditions
oc -n openshift-cnv get pods
oc -n openshift-cnv get events --sort-by=.lastTimestamp | tail -20
```

Common causes:
- Operator CSV not yet succeeded — wait for it:
  ```sh
  oc -n openshift-cnv get csv -w
  ```
- Missing RBAC — check the gitops ClusterRoleBinding from `bootstrap/`.

### VM stuck in Scheduling or not starting

```sh
oc -n virt-demo describe vm fedora-demo
oc -n virt-demo describe vmi fedora-demo
oc -n virt-demo get events --sort-by=.lastTimestamp | tail -20
```

Common causes:
- No nodes with hardware virtualization support. Check:
  ```sh
  oc get nodes -o json \
    | jq '.items[].status.allocatable["devices.kubevirt.io/kvm"]'
  ```
  If null or `"0"`, the nodes do not expose `/dev/kvm`. On AWS, only
  `.metal` instance types guarantee this.
- Containerdisk image pull failure — check pod events for image pull errors.

### Argo sync stuck on VirtualMachine — CRD not found

The `SkipDryRunOnMissingResource=true` syncOption should handle this.
If it still fails, the operator may not have installed its CRDs yet.
Force a re-sync after the operator CSV is ready:
```sh
oc -n openshift-gitops annotate application cnv-demo \
  argocd.argoproj.io/refresh=hard --overwrite
```

## Tear down

```sh
oc delete -f demos/cnv-demo/application.yaml
```

Argo prunes all resources including the operator Subscription,
HyperConverged CR, the sample VM, and the observability CR. Note that
`cnv-mtv-integrations` will be set back to `false` in the MCH and the
observability namespace will be removed, but the S3 bucket and IAM
resources are not cleaned up automatically.
