# rhoai-demo

Stands up Red Hat OpenShift AI (RHOAI) on the cluster by creating a `DSCInitialization` and a `DataScienceCluster` CR. Relies on the `rhods-operator` Subscription already installed via `operators/rhoai/`.

## Enabled components

- `dashboard` — the RHOAI web UI
- `workbenches` — Jupyter notebook pods
- `datasciencepipelines` — Kubeflow Pipelines
- `kserve` (RawDeployment mode) — model serving without Service Mesh or Knative Serverless

Everything else (`modelmeshserving`, `codeflare`, `ray`, `kueue`, `trainingoperator`, `trustyai`) is set to `Removed`. Flip them to `Managed` in `manifests/datasciencecluster.yaml` as needed.

KServe is configured with `defaultDeploymentMode: RawDeployment` so `InferenceService` CRs render to plain Deployment + Service + Route — no Knative, no Service Mesh prereqs. GPU workloads rely on NFD + NVIDIA GPU Operator installed from `operators/nfd` and `operators/nvidia-gpu-operator`, activated via CRs in `cluster-config/`.

## Granite LLM

`manifests/granite-llm/` deploys IBM Granite 3.1 8B Instruct via vLLM on KServe. Sync waves ensure ordering: namespace → PVC → ServingRuntime → download Job → InferenceService.

- **Namespace:** `llm-serving` (labeled for RHOAI dashboard).
- **Model storage:** 30 Gi `gp3-csi` PVC `granite-model`; populated by a one-shot Job that pulls weights from `ibm-granite/granite-3.1-8b-instruct` on HuggingFace (no token required). The Job is idempotent — re-running after completion is a no-op.
- **Runtime:** namespace-scoped `vllm-cuda-runtime` ServingRuntime using the modh vLLM CUDA image.
- **Model:** InferenceService `granite` requests 1× `nvidia.com/gpu` (A10G/24 GB is the target).

### Validate

```sh
oc -n llm-serving get job granite-model-download -w               # wait for Completed
oc -n llm-serving get inferenceservice granite -w                 # wait for READY=True
oc -n llm-serving get route granite                               # external URL
URL=$(oc -n llm-serving get route granite -o jsonpath='{.spec.host}')
curl -sk "https://${URL}/v1/models" | jq .
curl -sk "https://${URL}/v1/completions" -H 'Content-Type: application/json' -d '{
  "model": "granite-3-1-8b-instruct",
  "prompt": "Explain Kubernetes to a chef:",
  "max_tokens": 128
}' | jq .
```

### Notes

- The vLLM image in `vllm-serving-runtime.yaml` is the Red Hat-shipped SHA-pinned `registry.redhat.io/rhoai/odh-vllm-cuda-rhel9` image, taken from the `vllm-cuda-runtime-template` on the cluster. When you upgrade RHOAI, re-pull the SHA with:
  ```sh
  oc -n redhat-ods-applications get template vllm-cuda-runtime-template \
    -o jsonpath='{.objects[0].spec.containers[0].image}'; echo
  ```
- First InferenceService pod start after model download takes ~2–3 min (vLLM compiles CUDA kernels and loads weights).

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
