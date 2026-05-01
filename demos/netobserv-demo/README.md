# netobserv-demo

Network Observability for OpenShift — eBPF-based flow collection, Loki-backed
storage, and the OpenShift console Network Traffic plugin. Deploys a LokiStack
(S3-backed) and a FlowCollector that captures network flows with packet-drop
detection, DNS tracking, and TCP round-trip time metrics.

## Architecture

```
eBPF Agent (per node) --> Processor --> Loki (LokiStack in netobserv namespace)
                                            |
                                            v
                                         AWS S3

Console Plugin (Observe > Network Traffic) reads from Loki
```

## Prerequisites

- Loki Operator and Network Observability Operator installed and CSVs
  `Succeeded` (auto-synced from `operators/kustomization.yaml`):
  ```sh
  oc -n openshift-operators-redhat get csv   # loki-operator
  oc -n openshift-netobserv-operator get csv  # netobserv-operator
  ```
- An AWS S3 bucket for Loki storage.
- AWS credentials (access key ID + secret access key) with read/write
  access to the bucket.

## Setup

### 1. Create the S3 bucket and credentials

**Option A — automated (recommended):**

The `setup-s3.sh` script creates the S3 bucket, an IAM user with
least-privilege access, and generates `manifests/loki-s3-secret.yaml`:
```sh
# Uses your default AWS region, auto-generates a bucket name
./demos/netobserv-demo/setup-s3.sh

# Or specify region / bucket name
./demos/netobserv-demo/setup-s3.sh -r us-east-2 -b my-loki-bucket
```

Then apply the generated secret:
```sh
oc create namespace netobserv 2>/dev/null || true
oc apply -f demos/netobserv-demo/manifests/loki-s3-secret.yaml
```

**Option B — manual:**

```sh
cp demos/netobserv-demo/manifests/loki-s3-secret.yaml.example \
   demos/netobserv-demo/manifests/loki-s3-secret.yaml
```

Edit `loki-s3-secret.yaml` and fill in:
- `bucketnames` — your S3 bucket name
- `endpoint` — e.g. `https://s3.us-east-1.amazonaws.com`
- `access_key_id` — AWS access key ID
- `access_key_secret` — AWS secret access key
- `region` — e.g. `us-east-1`

Apply it to the cluster:
```sh
oc create namespace netobserv 2>/dev/null || true
oc apply -f demos/netobserv-demo/manifests/loki-s3-secret.yaml
```

**Do not commit `loki-s3-secret.yaml`** — it is gitignored.

### 2. Deploy the Argo Application

```sh
oc apply -f demos/netobserv-demo/application.yaml
oc -n openshift-gitops get application netobserv-demo
```

## Validate

```sh
# LokiStack should be Ready
oc -n netobserv get lokistack netobserv-loki

# FlowCollector should be Ready
oc get flowcollector cluster

# eBPF agent pods running on each node
oc -n netobserv get pods -l app=netobserv-ebpf-agent

# Processor pods running
oc -n netobserv get pods -l app=netobserv-flowlogs-pipeline

# Console plugin registered
oc get consoleplugin netobserv-plugin
```

Open the OpenShift console and navigate to **Observe > Network Traffic**.
You should see flow data appearing within a few minutes.

## Demonstrating packet flows

The **Observe > Network Traffic** view in the OpenShift console has three tabs:

- **Overview** — aggregated traffic metrics filterable by node, namespace, pod,
  and service.
- **Topology** — graphical view of traffic between workloads showing volume and
  direction.
- **Traffic flows** — raw flow table with per-connection details (source/dest,
  protocol, bytes, packets, DNS, RTT, drops).

Filters let you narrow to specific namespaces, pods, ports, protocols, or
CIDR ranges. The FlowCollector is configured with `PacketDrop`, `DNSTracking`,
and `FlowRTT` features so all three data enrichments appear in flow records.

## Packet capture

Packet capture is available two ways:

**From the OpenShift console:**
Navigate to Observe > Network Traffic, filter to the traffic of interest,
and export the flows. For pcap-level capture, use the CLI below.

**From the CLI (`oc netobserv` plugin):**
```sh
# Capture packets cluster-wide (Ctrl-C to stop)
oc netobserv packets

# Capture packets from a specific namespace
oc netobserv packets -n <namespace>

# Capture and write to a pcap file
oc netobserv packets -n <namespace> --output-file capture.pcap

# Capture flows (enriched with K8s metadata)
oc netobserv flows -n <namespace>
```

Install the CLI plugin from
<https://github.com/netobserv/network-observability-cli>.

## Sampling rate

The FlowCollector is configured with `sampling: 50` (1 in 50 packets).
For full-fidelity capture during debugging, set it to `1`:
```sh
oc patch flowcollector cluster --type=merge \
  -p '{"spec":{"agent":{"ebpf":{"sampling":1}}}}'
```

Set it back to 50 for normal operation to reduce Loki storage costs.

## Troubleshooting

### LokiStack not becoming ready

```sh
oc -n netobserv get pods
oc -n netobserv get events --sort-by=.lastTimestamp | tail -20
```

Common causes:
- S3 credentials Secret missing or incorrect:
  ```sh
  oc -n netobserv get secret loki-s3
  ```
- S3 bucket does not exist or IAM permissions are insufficient.
- Wrong endpoint format (should be `https://s3.<region>.amazonaws.com`).

### No flows appearing in the console

- Check eBPF agent pods:
  ```sh
  oc -n netobserv logs -l app=netobserv-ebpf-agent --tail=20
  ```
- Check processor pods:
  ```sh
  oc -n netobserv logs -l app=netobserv-flowlogs-pipeline --tail=20
  ```
- Verify the console plugin is registered:
  ```sh
  oc get consoles.operator.openshift.io cluster -o jsonpath='{.spec.plugins}'
  ```
  `netobserv-plugin` should be in the list.

## Tear down

```sh
oc delete -f demos/netobserv-demo/application.yaml
oc -n netobserv delete secret loki-s3
```

The operators (Loki Operator, Network Observability Operator) remain
installed — they are managed by `operators/kustomization.yaml`.
