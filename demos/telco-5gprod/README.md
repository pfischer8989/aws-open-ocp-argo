# telco-5gprod

The 5G network operations center from [Telco-AIX](https://github.com/open-experiments/Telco-AIX) (`5gprod`) on OpenShift, with its root-cause analysis written by a model served on OpenShift AI instead of OpenAI.

The app replays 5G core metrics for the AMF, SMF and UPF. An isolation forest marks anomalies. The matching metric rows and active alerts go to a language model, which writes the root cause and recommendations. A Dash page replays the result.

## What gets deployed

`manifests/` (one Argo Application, `application.yaml`):

| Wave | Resource | Purpose |
|------|----------|---------|
| -2 | Namespace `telco-5gprod` | everything below lives here |
| 0 | PVC `granite-model`, Job `granite-model-download`, ServingRuntime `vllm-cuda-runtime` | weights of IBM Granite 3.1 8B Instruct from Hugging Face and a vLLM runtime |
| 0 | ImageStream, BuildConfig `telco-5gprod`, ConfigMap `telco-5gprod-patches` | builds the app in the cluster |
| 0 | PVC `noc-processed-data` | where preprocessing writes its results |
| 1 | InferenceService `granite` | the model, 1 GPU, OpenAI-compatible API on port 8080 |
| 2 | Job `noc-preprocess` | anomaly detection and root-cause analysis, once |
| 3 | Deployment, Service, Route `telco-5gprod` | the operations center on port 35004 |

OpenShift AI, NFD, the NVIDIA GPU operator and the `gp3-immediate` storage class come from `demos/rhoai-demo` and `cluster-config`, which `demo.yaml` lists under `argo.requires`. Deploying this demo needs a node with one 24 GB GPU (an A10G is enough).

## How the app is built

The BuildConfig clones Telco-AIX at the pinned commit `88e1365` and builds `5gprod/` with an inline Dockerfile on `ubi9/python-312` (the upstream `requirements.txt` needs numpy 2.5, which needs Python 3.12). `manifests/build/apply_patches.py` then edits the checkout. Each edit must match exactly once, so a changed upstream file fails the build instead of keeping an OpenAI call:

- `ChatOpenAI` reads `LLM_BASE_URL` and `LLM_MODEL` and points at the model's in-cluster service.
- `OpenAIEmbeddings` becomes `LocalEmbeddings` (`manifests/build/local_embeddings.py`), a hashing embedding that needs no network or key. The FAISS index only looks up metric rows by timestamp text.
- The isolation forest's tree count and the interval between analyses become environment variables (`IF_TREES`, `RCA_EVERY_MINUTES`). The job sets 20 and 30, so it finishes in minutes instead of an hour.
- Three `langchain.*` imports move to `langchain_core` and `langchain_text_splitters`, which langchain 1.x requires.
- `str(analysis)` becomes `analysis.content`, so the page shows the answer and not the message object.

To move to a newer Telco-AIX, change `ref` in `manifests/app-build.yaml` and rebuild.

## Deploy

```sh
oc apply -f demos/rhoai-demo/application.yaml
oc apply -f demos/telco-5gprod/application.yaml
oc -n telco-5gprod get job,inferenceservice,deploy
oc -n telco-5gprod get route telco-5gprod -o jsonpath='{.spec.host}'
```

Order matters on a bare cluster: the model needs RHOAI and the GPU operator first. The installer page does this for you from `demo.yaml`.

## Validate

```sh
oc -n telco-5gprod get inferenceservice granite          # READY True
oc -n telco-5gprod get job noc-preprocess                # Complete
oc -n telco-5gprod logs job/noc-preprocess | tail -3     # Preprocessing complete
```

Open the route and press Play. Alerts, anomaly counts and the model's analysis appear as the replay advances.

## Tear down

```sh
oc delete -f demos/telco-5gprod/application.yaml
```

Argo prunes the namespace contents, including both volumes.
