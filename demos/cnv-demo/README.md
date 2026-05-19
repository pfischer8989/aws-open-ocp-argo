# cnv-demo

OpenShift Virtualization (CNV) — installs the `kubevirt-hyperconverged`
operator, activates the platform with a HyperConverged CR, and deploys a
sample Fedora VM using a containerdisk (no storage prerequisites). The VM
starts automatically and is accessible via the OpenShift console's
VirtualMachines view or `virtctl`.

## Architecture

```
Argo CD syncs:
  1. CNV operator Subscription (openshift-cnv namespace)       sync-wave -5
  2. HyperConverged CR (activates KubeVirt + CDI + networking) sync-wave  0
  3. Fedora VM (containerdisk, ephemeral root disk)            sync-wave  1
```

## Prerequisites

- OpenShift cluster with bare-metal or virtualization-capable nodes
  (nested virt or bare metal). Standard AWS metal instance types
  (`m5.metal`, `m5zn.metal`, `c5.metal`, etc.) work. Regular AWS
  instance types (e.g. `m5.xlarge`) will work only if the instance
  supports nested virtualization.
- The `redhat-operators` CatalogSource available in `openshift-marketplace`
  (default on all OpenShift clusters).

## Deploy

```sh
oc apply -f demos/cnv-demo/application.yaml
oc -n openshift-gitops get application cnv-demo
```

The operator installs first (sync-wave -5), then the HyperConverged CR
activates the platform (sync-wave 0), and finally the Fedora VM is
created and started (sync-wave 1). Full convergence takes 5-10 minutes
depending on cluster size.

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
HyperConverged CR, and the sample VM.
