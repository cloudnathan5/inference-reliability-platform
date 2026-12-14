# 21 — Running on a multi-GPU instance

The launchable defaults to one GPU. This branch adds a **values overlay,
DCGM metrics, alerts and dashboard panels** so the same stack runs
correctly on a 2/4/8-GPU Brev instance. Nothing about bootstrap changes:
`bootstrap/install.sh` is GPU-count agnostic, and the GPU Operator's
device plugin advertises every GPU on the node automatically.

```bash
kubectl get node -o jsonpath='{.items[0].status.allocatable.nvidia\.com/gpu}'
```

## 1. Pick a layout

| Layout | Use when | Values |
|---|---|---|
| **A. N replicas × 1 GPU** (data parallel) | Model fits one GPU (the default 7–8B) | `gpu: 1`, `autoscaling.maxReplicas: N-1`, RollingUpdate |
| **B. 1 replica × N GPUs** (tensor parallel) | Model doesn't fit one GPU (70B) | `gpu: N`, `tensorParallelSize: N`, Recreate, `shmSize: 16Gi` |
| C. mixed (e.g. 2 × 2 on 4 GPUs) | Big model *and* scale-out | `gpu: 2`, `tensorParallelSize: 2`, `maxReplicas: 2` |

Layout A is the one that exercises the rest of the platform: with a single
replica, the EPP has one endpoint to pick from and KEDA is pinned at
`maxReplicas: 1`. With N replicas, the EPP's queue / KV-cache /
prefix-cache scorers actually route, and KEDA actually scales.

All of it lives in [`charts/llama-8b/values-multigpu.yaml`](../charts/llama-8b/values-multigpu.yaml),
layered on top of `values.yaml` by `apps/llama.yaml`:

```yaml
helm:
  releaseName: llama
  valueFiles:
    - values.yaml
    - values-multigpu.yaml
```

Remove the second entry to go back to the single-GPU shape.

### Chart knobs added

| Value | Default | Effect |
|---|---|---|
| `tensorParallelSize` | `1` | Adds `--tensor-parallel-size` to vLLM (both the OTLP bash path and the plain `args` path). Template fails if `gpu < tensorParallelSize`. |
| `strategy` | `{type: Recreate}` | Passed straight to the Deployment. Use RollingUpdate only if a whole replica's worth of GPUs is spare. |
| `autoscaling.targetInFlightPerReplica` | `1` | KEDA threshold on `running + waiting` per replica. 1 is fine for the demo; 8–16 is realistic once there are several replicas. |

### Sizing rules

- `maxReplicas × gpu` must be ≤ allocatable GPUs, or extra replicas sit
  `Pending` and KEDA keeps trying.
- With RollingUpdate, keep `gpu` GPUs free for the surge pod — hence
  `maxReplicas: 3` on a 4-GPU node in the overlay.
- `local-path` RWO is per-*node*, so replicas on the same node share the
  HF cache PVC. Multi-node needs a shared storage class (see
  [`19-extending.md`](19-extending.md)).
- Tensor parallel: NCCL uses `/dev/shm` between ranks — 2Gi is not enough;
  the Kyverno shm policy only checks that a memory `emptyDir` exists, not
  its size.

## 2. DCGM on many GPUs

`apps/gpu-operator.yaml` now ships its own metrics CSV
(`dcgmExporter.config`, ConfigMap `dcgm-exporter-metrics`). It is a
superset of the exporter's default `dcp-metrics-included.csv`, adding:

| Field | Why |
|---|---|
| `DCGM_FI_PROF_SM_ACTIVE`, `_SM_OCCUPANCY` | Real compute activity. `DCGM_FI_DEV_GPU_UTIL` only says "a kernel was running". |
| `DCGM_FI_PROF_NVLINK_TX/RX_BYTES` | Tensor-parallel all-reduce traffic |
| `DCGM_FI_DEV_NVLINK_*_ERROR_COUNT_TOTAL` | Link health (CRC, replay, recovery) |
| `DCGM_FI_DEV_ECC_SBE/DBE_VOL_TOTAL` | **Was already used** by `GPUECCDoubleBitError` and the ECC panel but not collected by default |
| `DCGM_FI_DEV_THERMAL_VIOLATION`, `_POWER_VIOLATION` | **Was already documented** but not collected; now drives `GPUThermalThrottling` |

`DCGM_FI_PROF_*` (DCP) fields need a data-center GPU that supports
profiling; on others the exporter logs that it skips them and keeps
running. Check what you actually get:

```bash
kubectl -n gpu-operator exec ds/nvidia-dcgm-exporter -- \
  curl -s localhost:9400/metrics | grep -o '^DCGM_FI_[A-Z_]*' | sort -u
```

### Pod ↔ GPU attribution

The exporter labels each GPU with the pod holding it (via the kubelet
pod-resources API). Because the ServiceMonitor uses `honorLabels: false`,
those land in Prometheus as **`exported_pod` / `exported_namespace`** (the
unprefixed `pod`/`namespace` are the exporter's own). Everything new
filters on `exported_namespace="llama"`. Verify on a live instance:

```promql
DCGM_FI_DEV_GPU_UTIL{exported_namespace="llama"}
```

### Version pins

Operator `v24.9.0` + exporter `3.3.9-3.6.1` cover Ampere and Hopper. For
Blackwell (B200/GB200) move to GPU Operator 25.x and a 4.x exporter.
NVSwitch systems (H100/B200 SXM 8-GPU) also need Fabric Manager on the
host — that's the machine image's job, not this repo's.

## 3. Alerts that changed

| Alert | Change |
|---|---|
| `VLLMGPUUnderutilized` | `avg()` now only over GPUs bound to `llama` pods. Node-wide average fired falsely when idle GPUs diluted it. |
| `GPUThermalThrottling` | Uses `rate(DCGM_FI_DEV_THERMAL_VIOLATION)` (>10% of time throttled). The old `DCGM_FI_DEV_CLOCKS_EVENT_REASONS` series was never exported. |
| `GPUCountDropped` *(new, critical)* | Fewer GPUs reporting than 1h ago — XID 79 / fell off the bus. |
| `GPUTensorParallelImbalance` *(new)* | SM-active spread > 30% across one pod's GPUs while serving. Never fires for 1-GPU pods. |
| `GPUNVLinkErrors` *(new)* | Any NVLink CRC/recovery error in 10m. |
| `GPURowRemapFailure` *(new, critical)* | HBM row remap failed — RMA. |

## 4. Dashboards that changed

- **NVIDIA GPU (DCGM)** — `Host` and `GPU` variables filter every panel.
  New "Multi-GPU" row: GPU → pod table, SM active, tensor-core active,
  TP rank imbalance, NVLink throughput + errors, PCIe throughput,
  throttled-time %.
- **Inference cost** — `gpu_count` was a constant `1`; it's now
  `count(DCGM_FI_DEV_GPU_UTIL)`. It deliberately counts *all* GPUs (you
  pay for idle ones too), and the util-weighted "idle $/hr" panels keep
  averaging over all GPUs for the same reason.

## 5. Deploying this branch

ArgoCD Applications track `targetRevision: main`. To run the branch
before merging, point the repo's Applications at it:

```bash
grep -l 'targetRevision: main' apps/*.yaml bootstrap/root-app.yaml \
  | xargs sed -i 's/targetRevision: main/targetRevision: multi-gpu/'
```

…commit that on the branch (and revert it before merging), or merge to
`main` once validated.

## 6. Not covered here

- **Multi-node**: placement (`podAntiAffinity`), shared storage, and
  distributed Loki/Tempo — see [`19-extending.md`](19-extending.md).
- **MIG**: `migManager` + `mig.strategy` in the operator values to split
  one big GPU into several `nvidia.com/mig-*` resources. The chart would
  need to request the MIG resource name instead of `nvidia.com/gpu`.
- **CI**: the kind e2e job stubs out the GPU. Multi-GPU coverage is the
  helm-unittest suite `charts/llama-8b/tests/multigpu_test.yaml`.
