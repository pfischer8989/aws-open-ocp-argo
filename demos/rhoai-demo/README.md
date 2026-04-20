# rhoai-demo

Stands up Red Hat OpenShift AI (RHOAI) on the cluster by creating a `DSCInitialization` and a `DataScienceCluster` CR. Relies on the `rhods-operator` Subscription already installed via `operators/rhoai/`.

## Enabled components

- `dashboard` — the RHOAI web UI
- `workbenches` — Jupyter notebook pods
- `datasciencepipelines` — Kubeflow Pipelines

Everything else (`kserve`, `modelmeshserving`, `codeflare`, `ray`, `kueue`, `trainingoperator`, `trustyai`) is set to `Removed` because they either require extra operators (Service Mesh, Serverless) or aren't needed for a baseline demo. Flip them to `Managed` in `manifests/datasciencecluster.yaml` once the prereqs are in place.

## Prerequisites

- `operators/rhoai/` synced and the operator CSV reports `Succeeded`:
  ```sh
  oc -n redhat-ods-operator get csv
  ```

## Deploy

```sh
oc apply -f demos/rhoai-demo/application.yaml
oc -n openshift-gitops get application rhoai-demo
```

First sync pulls in the DSCI, which provisions `redhat-ods-applications` and `redhat-ods-monitoring`. The DSC then rolls out the enabled components — dashboard comes up last.

## Validate

```sh
oc get dsci default-dsci -o jsonpath='{.status.phase}'; echo
oc get dsc default-dsc -o jsonpath='{.status.phase}'; echo
oc -n redhat-ods-applications get route rhods-dashboard -o jsonpath='{.spec.host}'; echo
```

Open the dashboard URL in a browser (OpenShift auth).

## Tear down

```sh
oc delete -f demos/rhoai-demo/application.yaml
```

Argo prunes the DSC and DSCI, which in turn tears down the RHOAI-managed namespaces. The operator itself (Subscription) stays — it's installed from `operators/rhoai/`.
