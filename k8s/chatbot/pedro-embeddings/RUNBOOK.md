# RUNBOOK: llama.cpp embedding server for Pedro

Serves **nomic-embed-text-v1.5** (768 dimensions) as an OpenAI-compatible
`/v1/embeddings` endpoint on port 8081, for Pedro's Redis vector search
(plan P-0001, Phase 2). The app calls
`http://pedro-embeddings.chatbot.svc.cluster.local:8081/v1` (see `iam_pedro`
`AGENTS.md`, `EMBEDDINGS_PATH`).

## Why llama.cpp (and not the old vLLM chart)

`helm/pedro-embed-server` is a vLLM chart that existed for **mempalace**,
which Phase 1 deprecated. vLLM is heavy and GPU-oriented; this is a small
(137M-param) embedding model running on CPU, where llama.cpp is lean and is
already the live pedrogpt inference engine. This folder supersedes that chart
for Pedro. (The chart itself is left in place; deleting it is a separate
decision for the owner.)

The image is the same `server-v1.2.0` build (revision `7b923e6`) that runs the
live pedrogpt sidecar, pinned by digest:
`sha256:40cc44ed0799371f6e1aba10425f8a6132298baa3fd14fe8008a2e09f2a21af7`
(checked 2026-12-25).

## Files

| File | What it is |
|------|------------|
| `10-pvc.yaml` | 1Gi Longhorn PVC for the model weights (`pedro-embeddings-model`) |
| `20-deployment.yaml` | llama.cpp server, embedding mode, port 8081 |
| `30-service.yaml` | ClusterIP `pedro-embeddings.chatbot.svc:8081` |

## Before you apply

### 1. Create the PVC and wait for it to bind

```sh
kubectl apply -f k8s/chatbot/pedro-embeddings/10-pvc.yaml
kubectl -n chatbot get pvc pedro-embeddings-model
# expect STATUS: Bound
```

### 2. Load the model into the PVC (one-time)

The weights are **not** in the image. Download the Q8_0 file (146 MB) from
Hugging Face into the PVC with a temp pod. The curl image is pinned by digest
and pulled from docker.io (not the in-cluster Zot), so it works on any node
including `refurb`, which currently cannot pull from Zot (see "Gotchas").
The download is verified with `sha256sum` against the SHA256 published on the
file's Hugging Face page (checked 2026-12-28); on mismatch the script deletes
the partial file and exits non-zero.

```sh
kubectl -n chatbot run model-fetch --rm -i --restart=Never \
  --image=docker.io/curlimages/curl:latest@sha256:7e4453d5b75226300a567e6b7b865d8c0da503d1550bbf5cd57849d69c8d9d4c \
  --overrides='{"spec":{"containers":[{"name":"model-fetch","image":"docker.io/curlimages/curl:latest@sha256:7e4453d5b75226300a567e6b7b865d8c0da503d1550bbf5cd57849d69c8d9d4c","volumeMounts":[{"name":"model","mountPath":"/models"}]}],"volumes":[{"name":"model","persistentVolumeClaim":{"claimName":"pedro-embeddings-model"}}]}}' \
  --command -- sh -c '
    curl -fL --retry 3 -o /models/nomic-embed-text-v1.5.Q8_0.gguf \
      https://huggingface.co/nomic-ai/nomic-embed-text-v1.5-GGUF/resolve/main/nomic-embed-text-v1.5.Q8_0.gguf
    actual=$(sha256sum /models/nomic-embed-text-v1.5.Q8_0.gguf | cut -d" " -f1)
    if [ "$actual" != "3e24342164b3d94991ba9692fdc0dd08e3fd7362e0aacc396a9a5c54a544c3b7" ]; then
      echo "SHA256 mismatch: got $actual" >&2
      rm -f /models/nomic-embed-text-v1.5.Q8_0.gguf
      exit 1
    fi
    ls -l /models/
  '
# expect: -rw-r--r-- ... /models/nomic-embed-text-v1.5.Q8_0.gguf  (~146 MB)
```

The file must be world-readable (it is, by curl's default umask) because the
server runs as a non-root user. If you re-download as a different user,
`chmod 644` it.

To switch quantization later (e.g. f16, 274 MB), download that file to a new
name and update the `-m` path in `20-deployment.yaml`.

## Apply

```sh
kubectl apply -f k8s/chatbot/pedro-embeddings/20-deployment.yaml
kubectl apply -f k8s/chatbot/pedro-embeddings/30-service.yaml
kubectl -n chatbot rollout status deploy/pedro-embeddings
```

The pod stays `NotReady` until the model is present and loaded (`/health`
returns 503 while loading). A 146 MB model loads in a few seconds on CPU.

## Verify

```sh
kubectl -n chatbot get pod -l app.kubernetes.io/name=pedro-embeddings

# The server reports the model under the --alias name.
kubectl -n chatbot run emb-tmp --rm -i --restart=Never \
  --image=docker.io/curlimages/curl:latest@sha256:7e4453d5b75226300a567e6b7b865d8c0da503d1550bbf5cd57849d69c8d9d4c \
  --command -- curl -s http://pedro-embeddings.chatbot.svc:8081/v1/models

# Embed a string and confirm the vector is 768 dims.
kubectl -n chatbot run emb-tmp --rm -i --restart=Never \
  --image=docker.io/curlimages/curl:latest@sha256:7e4453d5b75226300a567e6b7b865d8c0da503d1550bbf5cd57849d69c8d9d4c \
  --command -- sh -c 'curl -s http://pedro-embeddings.chatbot.svc:8081/v1/embeddings -H "content-type: application/json" -d "{\"model\":\"nomic-embed-text\",\"input\":\"hello pedro\"}" | python3 -c "import sys,json; print(len(json.load(sys.stdin)[\"data\"][0][\"embedding\"]))"'
# expect: 768
```

(If the temp pod has no `python3`, drop the pipe and eyeball the array length,
or `port-forward` and use a local client.)

## Operations

- **Restart / reload the model:** `kubectl -n chatbot rollout restart deploy/pedro-embeddings`.
- **Change the model or quantization:** load the new file into the PVC (step 2),
  update `-m` (and `--alias` if the name changes) in `20-deployment.yaml`, then
  `kubectl apply -f k8s/chatbot/pedro-embeddings/`.
- **Tune resources:** the Q8_0 model needs well under 1Gi RSS; the limits
  (2 CPU / 1Gi) leave headroom for batch embedding. Raise `cpu` if embedding
  latency becomes the bottleneck.
- **Logs:** `kubectl -n chatbot logs -l app.kubernetes.io/name=pedro-embeddings`.

## Gotchas worth remembering

- **The model must be in the PVC before the pod is useful.** If the pod is
  `CrashLoopBackOff` with a "model file not found" error, the download in
  "Load the model" has not run (or wrote to a different PVC). Re-run it.
- **`readOnlyRootFilesystem` is deliberately NOT set** on this container. A
  sibling inference workload (moonshine-stt) broke under it because its
  library writes `.lock` files beside the weights; llama.cpp's scratch-write
  behavior was not verified and cannot be tested from here. If you confirm it
  is safe, add `readOnlyRootFilesystem: true` under the container
  `securityContext` in `20-deployment.yaml`. The model PVC is already mounted
  read-only regardless.
- **`refurb` cannot pull from the in-cluster Zot registry** (missing
  `/etc/rancher/k3s/registries.yaml`), the same defect moonshine-stt works
  around with a temporary nodeAffinity. This workload is unaffected because
  its image comes from ghcr.io and the model-download pod uses a docker.io
  image -- but if you ever switch the server image to a Zot-hosted build, add
  the same refurb-excluding nodeAffinity until the node is repaired.
- **No GPU is scheduled.** This is a CPU embedding model by design; do not add
  a GPU nodeSelector. Placement is left to the scheduler (no affinity set) --
  if you want it on a specific node, add a `nodeSelector` here.
- **The endpoint is unauthenticated inside the cluster** and has no Ingress.
  If you ever expose it, create a Secret out-of-band and add auth in front;
  the server itself does not enforce a token.
