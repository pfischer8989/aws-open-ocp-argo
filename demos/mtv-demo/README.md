# mtv-demo

Full virtualization modernization demo — installs OpenShift Virtualization
(CNV), the Migration Toolkit for Virtualization (MTV), the Migration
Toolkit for Applications (MTA), and ACM MultiCluster Observability.
Deploys a Fedora VM running a Spring Boot application (Petclinic) to
demonstrate the complete journey:

1. **Migrate** a VM between OpenShift clusters (MTV)
2. **Observe** VM and migration metrics across clusters (ACM Observability)
3. **Analyze** the application for containerization (MTA)
4. **Containerize** the workload via a Tekton pipeline (OpenShift Pipelines)

Deploy on **both** clusters independently. One cluster acts as the
migration source (where the VM lives), the other as the destination.

## Architecture

```
Argo CD syncs (per cluster):
  1. CNV operator Subscription (openshift-cnv namespace)       sync-wave -5
  2. MTV operator Subscription (openshift-mtv namespace)       sync-wave -5
  3. MTA operator Subscription (openshift-mta namespace)       sync-wave -5
  3b. Pipelines operator Subscription (openshift-operators)    sync-wave -5
  4. MultiClusterHub patch (enable cnv-mtv-integrations)       sync-wave -3
  5. Observability namespace                                   sync-wave -2
  6. virt-demo namespace                                       sync-wave -2
  7. MultiClusterObservability CR (Thanos + Grafana)           sync-wave -1
  8. HyperConverged CR (activates KubeVirt + CDI)              sync-wave  0
  9. ForkliftController CR (activates MTV/Forklift)            sync-wave  0
 10. Tackle CR (activates MTA platform + web UI)               sync-wave  0
 11. Fedora VM (PVC-backed, running Spring Petclinic)          sync-wave  1
 12. Pipeline namespace + PVC + RBAC                           sync-wave  1-2
 13. Tekton Pipeline + custom Task + Deployment/Svc/Route      sync-wave  2

Manual (pre-deploy):
  - S3 bucket + thanos-object-storage secret for observability

Manual (cross-cluster migration):
  - Provider secret + Provider CR for the remote cluster
  - NetworkMap, StorageMap, and Migration Plan

Manual (application modernization):
  - MTA analysis of Spring Petclinic source code
  - Review migration report
  - Trigger Tekton PipelineRun to build and deploy as container
```

## Prerequisites

- Two OpenShift clusters with bare-metal or virtualization-capable nodes.
  AWS metal instance types (`m5.metal`, `c5.metal`, etc.) work. AWS
  `c8i`/`m8i`/`r8i` instances support nested virtualization when enabled
  (see `../cnv-demo/virt-enable.sh`).
- The `redhat-operators` CatalogSource available in `openshift-marketplace`.
- ACM (Advanced Cluster Management) installed on each cluster with a
  `MultiClusterHub` CR in `open-cluster-management`.
- The `gp3-csi` StorageClass available (default on AWS OpenShift).

## Deploy

### 1. Set up observability S3 storage

The MultiClusterObservability CR requires a `thanos-object-storage`
secret to exist before it can reconcile. Run the setup script to create
the S3 bucket, IAM user, and secret:

```sh
./demos/mtv-demo/setup-observability-s3.sh -r us-west-2
```

Then create the namespace and apply the secret:

```sh
oc create namespace open-cluster-management-observability
oc apply -f demos/mtv-demo/manifests/observability/thanos-object-storage-secret.yaml
```

Repeat on the second cluster (the same S3 bucket can be shared, or
create a separate one per cluster).

### 2. Enable nested virtualization (if using c8i/m8i/r8i instances)

```sh
./demos/cnv-demo/virt-enable.sh
```

### 3. Deploy the Argo application (on each cluster)

```sh
oc apply -f demos/mtv-demo/application.yaml
oc -n openshift-gitops get application mtv-demo
```

The operators install first (sync-wave -5), ACM is patched (sync-wave -3),
observability starts (sync-wave -2/-1), the platform CRs activate
(sync-wave 0), and the Fedora VM is created (sync-wave 1). The VM boots,
downloads the Fedora cloud image into a PVC, then cloud-init installs
Java, clones Spring Petclinic, builds it, and starts it on port 8080.
Full convergence takes 10-15 minutes.

Repeat on the second cluster.

### 4. Set up cross-cluster migration (MTV)

Once both clusters are running, configure the migration on the
**destination** cluster (the cluster that will receive the migrated VM).

#### a. Create a ServiceAccount on the source cluster

```sh
# On the SOURCE cluster
oc create serviceaccount mtv-migration -n openshift-mtv
oc adm policy add-cluster-role-to-user cluster-admin \
  system:serviceaccount:openshift-mtv:mtv-migration

# Create a long-lived token
oc create token mtv-migration -n openshift-mtv --duration=8760h
```

#### b. Create the provider secret on the destination cluster

Copy `migration/remote-provider-secret.yaml.example` to
`migration/remote-provider-secret.yaml` and fill in:
- `<SERVICE_ACCOUNT_TOKEN>` — the token from step (a)
- `<SOURCE_CLUSTER_DOMAIN>` — e.g. `aws1.sandbox5235.opentlc.com`

```sh
# On the DESTINATION cluster
oc apply -f demos/mtv-demo/migration/remote-provider-secret.yaml
```

#### c. Create the provider, maps, and plan

Edit the `.example` files in `migration/` to replace
`<SOURCE_CLUSTER_DOMAIN>` with the actual source cluster domain, then
apply them on the destination cluster:

```sh
# On the DESTINATION cluster
oc apply -f demos/mtv-demo/migration/remote-provider.yaml
oc apply -f demos/mtv-demo/migration/networkmap.yaml
oc apply -f demos/mtv-demo/migration/storagemap.yaml
oc apply -f demos/mtv-demo/migration/plan.yaml
```

#### d. Execute the migration

From the ACM console, navigate to **Infrastructure > Virtual Machines >
Migration Plans** and start the plan. Or via CLI:

```sh
cat <<EOF | oc apply -f -
apiVersion: forklift.konveyor.io/v1beta1
kind: Migration
metadata:
  name: migrate-fedora-demo
  namespace: openshift-mtv
spec:
  plan:
    name: migrate-fedora-demo
    namespace: openshift-mtv
EOF
```

### 5. View observability dashboards

ACM MultiCluster Observability provides Grafana dashboards for VM and
migration metrics across both clusters.

#### a. Access the Grafana console

```sh
oc -n open-cluster-management-observability get route grafana -o jsonpath='{.spec.host}'; echo
```

Open the URL in a browser.

#### b. Available dashboards

With CNV and MTV installed, the following dashboards are available:

- **ACM > Clusters Overview** — cluster health, resource usage across
  both clusters
- **KubeVirt > Virtual Machines** — VM CPU, memory, network, and disk
  I/O metrics
- **KubeVirt > VM Migration** — migration progress, data transfer
  rates, duration

You can also create custom dashboards or alerts for migration SLAs.

### 6. Analyze the application with MTA

After the VM is migrated (or on either cluster), use MTA to analyze the
Spring Petclinic application and generate a containerization roadmap.

#### a. Access the MTA web UI

```sh
oc -n openshift-mta get route mta -o jsonpath='{.spec.host}'; echo
```

Open the URL in a browser and log in.

#### b. Create an application

1. In the MTA UI, go to **Application Inventory > Create Application**
2. Set the name to `spring-petclinic`
3. Under **Source**, select **Source code** and enter:
   - Repository: `https://github.com/spring-projects/spring-petclinic`
   - Branch: `main`
4. Save the application

#### c. Run the analysis

1. Select the `spring-petclinic` application
2. Click **Analyze**
3. Select target: **Containerization** and **OpenShift**
4. Start the analysis

MTA will scan the source code and generate a report showing:
- Migration effort estimate
- Mandatory and optional changes for containerization
- Specific code changes needed (e.g., externalize configuration,
  handle persistent storage, adapt health checks)
- A recommended Dockerfile / container build strategy

#### d. Review the report

The analysis report provides actionable guidance for converting the
Spring Boot application from a VM-hosted deployment to a containerized
workload on OpenShift. Key areas it typically identifies:

- **Externalize configuration** — move from filesystem-based config to
  environment variables or ConfigMaps
- **Health endpoints** — add Spring Boot Actuator for liveness/readiness
  probes
- **Persistent storage** — adapt file-based storage to PVCs or object
  storage
- **Container build** — recommended base image and Dockerfile

### 7. Containerize with Tekton Pipelines

After MTA confirms the application is cloud-ready, deploy it as a
container using a Tekton pipeline. The OpenShift Pipelines operator is
installed automatically by Argo CD (sync-wave -5). The pipeline
resources (namespace, PVC, RBAC, Pipeline, Deployment, Service, Route)
are synced to the `petclinic-containerized` namespace.

#### a. Verify the pipeline is ready

```sh
oc get pipeline -n petclinic-containerized
oc get task create-dockerfile -n petclinic-containerized
```

#### b. Run the pipeline

The PipelineRun is not synced by Argo CD — trigger it manually:

```sh
cat <<EOF | oc create -f -
apiVersion: tekton.dev/v1
kind: PipelineRun
metadata:
  generateName: petclinic-build-
  namespace: petclinic-containerized
spec:
  pipelineRef:
    name: build-and-deploy-petclinic
  workspaces:
    - name: source
      persistentVolumeClaim:
        claimName: petclinic-workspace
    - name: maven-settings
      emptyDir: {}
EOF
```

#### c. Monitor the build

```sh
oc get pipelinerun -n petclinic-containerized
oc get taskrun -n petclinic-containerized
```

The pipeline runs five tasks in sequence:

1. **clone** — clones the Spring Petclinic repo from GitHub
2. **build-jar** — builds the JAR with Maven (`-DskipTests`)
3. **create-dockerfile** — writes a Dockerfile using
   `ubi9/openjdk-17-runtime` as the base image
4. **build-image** — builds the container image with Buildah and
   pushes to the internal registry
5. **deploy** — rolls out the Deployment with the new image

Total build time is approximately 3–5 minutes.

#### d. Verify the containerized application

```sh
oc get pods -n petclinic-containerized -l app=spring-petclinic
oc get route spring-petclinic -n petclinic-containerized -o jsonpath='{.spec.host}'; echo
```

Open the route URL in a browser to see the same Petclinic application
now running as a container instead of inside a VM.

## Validate

```sh
# CNV operator + HyperConverged are available
oc -n openshift-cnv get hyperconverged kubevirt-hyperconverged \
  -o jsonpath='{.status.conditions[?(@.type=="Available")].status}'; echo

# MTV operator installed
oc -n openshift-mtv get csv -l operators.coreos.com/mtv-operator.openshift-mtv

# ForkliftController is ready
oc -n openshift-mtv get forkliftcontroller mtv

# MTA operator installed
oc -n openshift-mta get csv -l operators.coreos.com/mta-operator.openshift-mta

# Tackle (MTA platform) is ready
oc -n openshift-mta get tackle mta

# MTA web UI route
oc -n openshift-mta get route mta

# Observability running
oc get multiclusterobservability observability
oc -n open-cluster-management-observability get pods

# Grafana route
oc -n open-cluster-management-observability get route grafana

# virt-handler running on each schedulable node
oc -n openshift-cnv get pods -l kubevirt.io=virt-handler

# VM is running
oc -n virt-demo get vm fedora-demo
oc -n virt-demo get vmi fedora-demo

# Spring Petclinic is running inside the VM
virtctl -n virt-demo ssh fedora@fedora-demo -- curl -s -o /dev/null -w '%{http_code}' http://localhost:8080

# Tekton pipeline resources
oc get pipeline -n petclinic-containerized
oc get task create-dockerfile -n petclinic-containerized
oc get pvc petclinic-workspace -n petclinic-containerized

# Containerized Petclinic (after pipeline run)
oc get pods -n petclinic-containerized -l app=spring-petclinic
oc get route spring-petclinic -n petclinic-containerized

# ACM cnv-mtv-integrations enabled
oc get multiclusterhub multiclusterhub -n open-cluster-management \
  -o jsonpath='{.spec.overrides.components[?(@.name=="cnv-mtv-integrations")].enabled}'; echo

# Provider connected (after migration setup)
oc -n openshift-mtv get providers
oc -n openshift-mtv get plans
```

## Troubleshooting

### ForkliftController stuck — not becoming ready

```sh
oc -n openshift-mtv get forkliftcontroller mtv -o yaml | grep -A5 conditions
oc -n openshift-mtv get pods
oc -n openshift-mtv get events --sort-by=.lastTimestamp | tail -20
```

Common causes:
- MTV operator CSV not yet succeeded:
  ```sh
  oc -n openshift-mtv get csv -w
  ```
- Missing RBAC — check the gitops ClusterRoleBinding from `bootstrap/`.

### Tackle CR stuck — MTA not starting

```sh
oc -n openshift-mta get tackle mta -o yaml | grep -A10 status
oc -n openshift-mta get pods
oc -n openshift-mta get events --sort-by=.lastTimestamp | tail -20
```

Common causes:
- MTA operator CSV not yet succeeded:
  ```sh
  oc -n openshift-mta get csv -w
  ```
- Insufficient cluster resources — MTA deploys several pods (UI, hub,
  keycloak, pathfinder). Ensure the cluster has capacity.

### Observability not starting

```sh
oc get multiclusterobservability observability -o yaml | grep -A10 conditions
oc -n open-cluster-management-observability get pods
oc -n open-cluster-management-observability get events --sort-by=.lastTimestamp | tail -20
```

Common causes:
- `thanos-object-storage` secret missing or incorrect. Verify:
  ```sh
  oc -n open-cluster-management-observability get secret thanos-object-storage
  ```
  If missing, re-run `setup-observability-s3.sh` and apply the secret.
- S3 bucket unreachable — check IAM credentials and bucket region.

### Provider not connecting to remote cluster

```sh
oc -n openshift-mtv get provider source-cluster -o yaml | grep -A10 conditions
```

Common causes:
- Invalid or expired ServiceAccount token. Regenerate:
  ```sh
  oc create token mtv-migration -n openshift-mtv --duration=8760h
  ```
- API URL unreachable — ensure both clusters can reach each other's
  API endpoints over the network.
- TLS certificate issues — if using self-signed certs, the provider
  secret may need a `cacert` field.

### VM stuck — DataVolume not provisioning

```sh
oc -n virt-demo get datavolume fedora-demo-rootdisk
oc -n virt-demo get pvc fedora-demo-rootdisk
oc -n virt-demo describe datavolume fedora-demo-rootdisk
```

Common causes:
- `gp3-csi` StorageClass not available:
  ```sh
  oc get storageclass gp3-csi
  ```
- CDI importer pod failing — check for image download issues:
  ```sh
  oc -n virt-demo get pods -l cdi.kubevirt.io=importer
  oc -n virt-demo logs -l cdi.kubevirt.io=importer
  ```

### Spring Petclinic not starting inside the VM

```sh
# Access the VM console
virtctl -n virt-demo console fedora-demo
# Login: fedora / fedora

# Check the service status
systemctl status petclinic.service
journalctl -u petclinic.service --no-pager -n 50

# Check if Java is installed
java -version

# Check if the build completed
ls -la /home/fedora/spring-petclinic/target/*.jar
```

Common causes:
- cloud-init still running (first boot takes 5-10 minutes to build):
  ```sh
  cloud-init status
  ```
- Maven build failed — check network access from the VM.

### Migration plan stuck or failing

```sh
oc -n openshift-mtv get migration migrate-fedora-demo -o yaml
oc -n openshift-mtv get plan migrate-fedora-demo -o yaml | grep -A20 conditions
oc -n openshift-mtv logs -l app=forklift-controller --tail=50
```

Common causes:
- NetworkMap or StorageMap misconfigured — verify source/destination
  storage classes and network types exist on both clusters.
- Insufficient resources on the destination cluster.

## Tear down

```sh
# Remove migration resources (if created)
oc delete migration migrate-fedora-demo -n openshift-mtv --ignore-not-found
oc delete plan migrate-fedora-demo -n openshift-mtv --ignore-not-found
oc delete storagemap mtv-storagemap -n openshift-mtv --ignore-not-found
oc delete networkmap mtv-networkmap -n openshift-mtv --ignore-not-found
oc delete provider source-cluster -n openshift-mtv --ignore-not-found
oc delete secret remote-cluster-credentials -n openshift-mtv --ignore-not-found

# Remove the Argo application (prunes all synced resources)
oc delete -f demos/mtv-demo/application.yaml
```

Repeat on the second cluster. Note that the S3 bucket and IAM resources
are not cleaned up automatically — remove them via the AWS console or
CLI if no longer needed.
