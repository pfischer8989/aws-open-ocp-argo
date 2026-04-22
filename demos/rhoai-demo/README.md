# rhoai-demo

Stands up Red Hat OpenShift AI (RHOAI) on the cluster by creating a `DSCInitialization` and a `DataScienceCluster` CR, then hosts IBM Granite 3.1 8B Instruct via vLLM on KServe. Relies on the `rhods-operator` Subscription already installed via `operators/rhoai/`.

## Enabled components

- `dashboard` — the RHOAI web UI
- `workbenches` — Jupyter notebook pods
- `datasciencepipelines` — Kubeflow Pipelines
- `kserve` (RawDeployment mode) — model serving without Service Mesh or Knative Serverless

Everything else (`modelmeshserving`, `codeflare`, `ray`, `kueue`, `trainingoperator`, `trustyai`) is set to `Removed`. Flip them to `Managed` in `manifests/datasciencecluster.yaml` as needed.

KServe is configured with `defaultDeploymentMode: RawDeployment` so `InferenceService` CRs render to plain Deployment + Service + Route — no Knative, no Service Mesh prereqs. GPU workloads rely on NFD + NVIDIA GPU Operator installed from `operators/nfd` and `operators/nvidia-gpu-operator`, activated via CRs in `cluster-config/`.

## Granite LLM

`manifests/granite-llm/` deploys IBM Granite 3.1 8B Instruct via vLLM on KServe. Sync waves ensure ordering: namespace (-2) → PVC + Job + ServingRuntime (0) → InferenceService (1).

- **Namespace:** `llm-serving` (labeled for RHOAI dashboard, `modelmesh-enabled: "false"`).
- **Model storage:** 30 Gi PVC `granite-model` on the `gp3-immediate` StorageClass (from `cluster-config/gp3-immediate-storageclass.yaml`). `Immediate` binding is required — see troubleshooting below.
- **Download:** a one-shot Job (`registry.access.redhat.com/ubi9/python-311`) pulls weights from `ibm-granite/granite-3.1-8b-instruct` on HuggingFace via `huggingface_hub.snapshot_download` (no token required, safetensors only — `.bin`, `original/*`, `consolidated*.pth` excluded). Writes a `.download-complete` marker; re-running is a no-op.
- **Runtime:** namespace-scoped `vllm-cuda-runtime` ServingRuntime using the Red Hat-shipped vLLM CUDA image. `--max-model-len=32768` — context big enough for agentic use (coding agents, multi-turn tool loops) while still fitting KV cache on a single A10G.
- **Model:** InferenceService `granite` requests 1× `nvidia.com/gpu` (tested on A10G/24 GB). Served model name is `granite` (comes from `{{.Name}}` in the runtime's `--served-model-name` arg).
- **Auth:** optional. If a Secret named `vllm-api-key` with key `api-key` exists in `llm-serving`, vLLM reads it via `VLLM_API_KEY` and requires a matching `Authorization: Bearer <key>` header. If no Secret, the endpoint is open — see "Enable API key auth" below.

### Validate

```sh
oc -n llm-serving get job granite-model-download -w               # wait for Completed
oc -n llm-serving get inferenceservice granite -w                 # wait for READY=True
oc -n llm-serving get route granite                               # external URL
URL=$(oc -n llm-serving get route granite -o jsonpath='{.spec.host}')
curl -sk "https://${URL}/v1/models" | jq .
curl -sk "https://${URL}/v1/completions" -H 'Content-Type: application/json' -d '{
  "model": "granite",
  "prompt": "Explain Kubernetes to a chef:",
  "max_tokens": 128
}' | jq .
```

### Enable API key auth

By default the Route is unauthenticated. To require a bearer token, create a Secret in `llm-serving` (it's not managed by Argo — out-of-band on purpose so the key doesn't end up in git):

```sh
API_KEY="$(openssl rand -hex 32)"
oc -n llm-serving create secret generic vllm-api-key --from-literal=api-key="${API_KEY}"
oc -n llm-serving rollout restart deploy/granite-predictor
echo "API key: ${API_KEY}"
```

Test:
```sh
URL=$(oc -n llm-serving get route granite -o jsonpath='{.spec.host}')
curl -sk "https://${URL}/v1/models" -H "Authorization: Bearer ${API_KEY}" | jq .
```

To turn auth back off: `oc -n llm-serving delete secret vllm-api-key && oc -n llm-serving rollout restart deploy/granite-predictor`.

### Point an AI coding agent (e.g. opencode) at it

vLLM's API is OpenAI-compatible. Most agents accept a custom base URL — set the provider to "openai-compatible" with:

- **Base URL:** `https://<route-host>/v1`
- **Model:** `granite`
- **API key:** whatever you generated above (or any non-empty string if auth is disabled)

Example opencode config snippet (`~/.config/opencode/config.json`):
```json
{
  "providers": {
    "granite": {
      "type": "openai-compatible",
      "baseURL": "https://<route-host>/v1",
      "apiKey": "<API_KEY>",
      "models": { "granite": {} }
    }
  }
}
```

Caveats: Granite 3.1 8B is small for agentic coding — fine for single-turn edits and explanations, weaker on long multi-step tool loops than frontier models. Context is capped at 32k (set via `--max-model-len` in the ServingRuntime).

### Notes

- The vLLM image in `vllm-serving-runtime.yaml` is the Red Hat-shipped SHA-pinned `registry.redhat.io/rhoai/odh-vllm-cuda-rhel9` image, taken from the `vllm-cuda-runtime-template` on the cluster. When you upgrade RHOAI, re-pull the SHA with:
  ```sh
  oc -n redhat-ods-applications get template vllm-cuda-runtime-template \
    -o jsonpath='{.objects[0].spec.containers[0].image}'; echo
  ```
- First InferenceService pod start after model download takes ~2–3 min (vLLM loads weights and builds CUDA graphs).
- If the predictor pod fails to start after bumping `--max-model-len`, the KV cache doesn't fit on the GPU. Check `oc -n llm-serving logs deploy/granite-predictor -c kserve-container | grep -i memory` and lower the value (try 16384).

## Prerequisites

- `operators/rhoai/`, `operators/nfd/`, `operators/nvidia-gpu-operator/` synced and their CSVs `Succeeded`:
  ```sh
  oc -n redhat-ods-operator get csv
  oc -n openshift-nfd get csv
  oc -n nvidia-gpu-operator get csv
  ```
- Cluster-wide CRs from `cluster-config/` applied: NFD instance, GPU `ClusterPolicy`, and the `gp3-immediate` StorageClass.
- At least one GPU-labeled node:
  ```sh
  oc get nodes -l nvidia.com/gpu.present=true \
    -o custom-columns=NAME:.metadata.name,GPU:.status.allocatable.nvidia\\.com/gpu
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

## Troubleshooting

Issues we hit while building this demo and how to diagnose them.

### GPU Operator: ClusterPolicy rejected with schema errors

`ClusterPolicy` schema varies by operator version. Symptoms we saw on v24.9:

- `.spec.driver.use_ocp_driver_toolkit: field not declared in schema` — drop the field entirely; v24.9 auto-detects OCP.
- Driver DaemonSet stuck `InvalidImageName` with image `nvcr.io/nvidia/driver:-rhel9.6` (empty version tag) — don't override `driver.repository` / `driver.image`; let the CSV defaults provide the correctly tagged image.

Inspect what the CSV expects:
```sh
oc -n nvidia-gpu-operator get csv -o yaml | less
oc get clusterpolicy -o yaml
oc -n nvidia-gpu-operator get pods
oc -n nvidia-gpu-operator describe pod -l app=nvidia-driver-daemonset | tail -30
```

### KServe ServingRuntime templates not where you expect

`oc get servingruntimetemplate` returns nothing — they're OpenShift `Template` objects, not a CRD:
```sh
oc -n redhat-ods-applications get templates -l opendatahub.io/dashboard=true
oc -n redhat-ods-applications get template vllm-cuda-runtime-template -o yaml
```

### PVC stuck `Pending` — WaitForFirstConsumer deadlock

Default AWS StorageClasses (`gp2-csi`, `gp3-csi`) use `volumeBindingMode: WaitForFirstConsumer`, which waits for a pod to consume the PVC before provisioning. Argo's default sync applies resources in Kind order and waits for each to be Healthy before moving on — so the PVC waits forever (no pod yet) and the Job/InferenceService never get created.

Diagnose:
```sh
oc -n llm-serving describe pvc granite-model            # will say "waiting for first consumer"
oc get sc
```

Fix: a dedicated `gp3-immediate` StorageClass with `volumeBindingMode: Immediate`. See `cluster-config/gp3-immediate-storageclass.yaml`. PVC references it via `storageClassName: gp3-immediate`.

### Argo sync operation stuck after a failed apply

After deleting resources manually, the `rhoai-demo` Application can get wedged with an in-flight operation that won't complete. Symptoms: sync status stays `OutOfSync`, namespace is empty, refreshes do nothing.
```sh
oc -n openshift-gitops patch application rhoai-demo \
  --type=json -p='[{"op":"remove","path":"/operation"}]'
oc -n openshift-gitops annotate application rhoai-demo \
  argocd.argoproj.io/refresh=hard --overwrite
```

### Download Job fails, pod logs gone

Job reports `BackoffLimitExceeded` but the pod was garbage-collected before logs could be captured. Our Job uses `restartPolicy: OnFailure`, so in-container restarts count toward `backoffLimit` — a fast-failing container (e.g. CLI arg parse error) can burn through the budget in seconds.

If the Job is failing, don't try to re-read gone pods — look at the recent events for clues, bump `backoffLimit` for more attempts, and re-sync after deleting the stale Job (Jobs are immutable on `spec.template`, so Argo won't replace it in place):
```sh
oc -n llm-serving get events --sort-by=.lastTimestamp | tail -30
oc -n llm-serving delete job granite-model-download
oc -n openshift-gitops patch application rhoai-demo \
  --type=merge -p '{"operation":{"sync":{"revision":"HEAD","prune":true}}}'
oc -n llm-serving get pods -w
oc -n llm-serving logs -f -l job-name=granite-model-download
```

The current Job uses Python `snapshot_download` directly (not the `huggingface-cli`) with numbered `[1/4]`…`[4/4]` breadcrumbs so whichever step fails is obvious from even a partial log.

### InferenceService never gets a pod — webhook denies with `cannot find container: kserve-container`

The KServe pod-mutator webhook expects the container in the rendered Deployment to be named `kserve-container` (matching the ServingRuntime's container name). If you set `spec.predictor.model.name` on the InferenceService, that value overrides the container name and the webhook fails:
```
admission webhook "inferenceservice.kserve-webhook-server.pod-mutator" denied the request:
Invalid configuration: cannot find container: kserve-container
```

Diagnose:
```sh
oc -n llm-serving get deploy,rs
oc -n llm-serving describe rs -l serving.kserve.io/inferenceservice=granite | tail -20
```

Fix: omit `model.name` from the InferenceService. Keep the container name from the ServingRuntime (`kserve-container`) and let the served model name come from the runtime's `--served-model-name={{.Name}}` arg (which evaluates to the InferenceService name, here `granite`).

### InferenceService pod is running but slow to become Ready

Normal. vLLM spends 2–3 minutes loading weights and building CUDA graphs on first start. Follow progress:
```sh
oc -n llm-serving logs -f -l serving.kserve.io/inferenceservice=granite -c kserve-container
```

## Tear down

```sh
oc delete -f demos/rhoai-demo/application.yaml
```

Argo prunes the DSC and DSCI, which in turn tears down the RHOAI-managed namespaces. The operator itself (Subscription) stays — it's installed from `operators/rhoai/`.
