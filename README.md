# k8s-gpu-cluster-starter

A small, free starting point for running NVIDIA GPUs on Kubernetes. It has a read-only preflight script that checks GPU nodes, GPU capacity, taints, GPU Operator pods and DCGM Exporter, a manifest checker that finds common GPU workload mistakes before you apply them, a GPU smoke test Job, and a starter vLLM deployment for one GPU.

![Kubernetes GPU cluster starter terminal demo](assets/demo.gif)

By Minda Shewangizaw. Generic material based on the public Kubernetes, NVIDIA GPU Operator, NVIDIA DCGM Exporter and vLLM documentation.

> Note: the manifests were checked with YAML parsing and kubeconform schema validation, and the scripts were checked with shellcheck and run against mock `kubectl` output, on a machine without a live GPU cluster. They haven't been run on a real Kubernetes cluster with NVIDIA GPUs yet, so try them on a test cluster first.

## What you need

- A Kubernetes cluster with NVIDIA GPU nodes, with the NVIDIA GPU Operator or device plugin installed
- `kubectl` access that can list nodes and pods in all namespaces
- `jq` for the preflight script
- Python 3.8 or newer with PyYAML for the manifest checker (`pip install pyyaml`)

## Quickstart

```bash
git clone https://github.com/mshew001/k8s-gpu-cluster-starter.git
cd k8s-gpu-cluster-starter
chmod +x scripts/*.sh scripts/*.py

# Check GPU resources in the cluster
./scripts/k8s-gpu-preflight.sh

# Check that a pod can get a GPU and run CUDA
kubectl apply -f manifests/gpu-smoke-test-job.yaml
kubectl wait --for=condition=complete job/gpu-smoke-test -n gpu-smoke --timeout=10m
kubectl logs -n gpu-smoke job/gpu-smoke-test

# Start a small vLLM server on one GPU
kubectl apply -f manifests/vllm-starter.yaml
kubectl rollout status deployment/vllm -n vllm --timeout=30m
```

## Preflight check

```bash
./scripts/k8s-gpu-preflight.sh
./scripts/k8s-gpu-preflight.sh --show-pods
./scripts/k8s-gpu-preflight.sh -n gpu-operator -c my-context
```

It prints a PASS/WARN/FAIL table for cluster access, GPU nodes, Ready and cordoned state, `nvidia.com/gpu` allocatable vs requested, pending GPU pods, GPU node taints, GPU Operator pods, DCGM Exporter pods and endpoints, and GPU pods stuck Terminating. It only reads from the cluster.

Exit codes: 0 = PASS, 1 = WARN, 2 = FAIL, 3 = usage error or missing tool.

## Manifest checker

```bash
python3 scripts/k8s-gpu-manifest-check.py manifests/
python3 scripts/k8s-gpu-manifest-check.py my-deployment.yaml
```

It looks at workloads that request NVIDIA GPUs and reports:

- GPU requests without a GPU limit, or GPU requests and limits that don't match
- missing toleration for the `nvidia.com/gpu` taint
- missing CPU or memory requests and limits
- inference containers (vLLM, TGI, Triton and similar) without readiness or startup probes
- multi-GPU or tensor parallel containers without a memory-backed `/dev/shm`
- untagged or `latest` images
- Deployments without a PodDisruptionBudget in the checked files

Exit codes: 0 = PASS, 1 = warnings only, 2 = failures, 3 = usage or parse error. Use `--strict` to treat warnings as failures.

## Manifests

- `manifests/gpu-smoke-test-job.yaml`: runs `nvidia-smi` and a small PyTorch CUDA check in a GPU pod, then cleans itself up after an hour.
- `manifests/vllm-starter.yaml`: one vLLM replica on one GPU, with startup, readiness and liveness probes, GPU tolerations, and a memory-backed `/dev/shm`. The model cache is an `emptyDir`, so the model downloads again when the pod moves.

## Going further

The full **Kubernetes GPU Cluster & Inference Ops Kit** adds:

- Commented production Helm values for the NVIDIA GPU Operator, including driver upgrade policy, air-gapped registry notes and upgrade hygiene
- kube-prometheus-stack values, a DCGM Exporter ServiceMonitor, 14 GPU alert rules and a Grafana dashboard
- Time-slicing and MIG sharing configs, with guidance on when to use each
- A production vLLM deployment with a model cache PVC, 2 GPUs with tensor parallelism, a PodDisruptionBudget and rolling update settings
- Priority classes, namespaces, ResourceQuotas and LimitRanges for production inference, batch training and dev teams
- `k8s-gpu-node-triage.sh`, which collects a diagnostics bundle for one GPU node without secrets or logs
- GPU node onboarding and upgrade/drain checklists
- A 17-page operations guide (Markdown and PDF) with runbooks for insufficient GPU errors, operator CrashLoopBackOff, CUDA version mismatch, Xid errors, vLLM out-of-memory problems and pods stuck Terminating

→ Kubernetes GPU Cluster & Inference Ops Kit: https://mshew001.gumroad.com/l/k8s-gpu-ops-kit

## License

MIT. See [LICENSE](LICENSE). NVIDIA, CUDA and DCGM are trademarks of NVIDIA Corporation. Kubernetes is a trademark of The Linux Foundation. This project is independent and not affiliated with NVIDIA or the Kubernetes project.

## More Free HPC & AI Infra Starters

Other free HPC and AI infra starters from me on GitHub:
- [slurm-docker-practice-lab](https://github.com/mshew001/slurm-docker-practice-lab): 3-node Slurm 24.11 cluster in Docker Compose for your laptop
- [hpc-ai-infra-interview-prep](https://github.com/mshew001/hpc-ai-infra-interview-prep): 25 HPC, Slurm and GPU interview questions with full answers
- [gpu-cluster-health-check](https://github.com/mshew001/gpu-cluster-health-check): GPU node quick check, top-10 Xid cheat sheet and starter Prometheus alerts
- [private-ai-server-starter](https://github.com/mshew001/private-ai-server-starter): self-hosted Ollama + Open WebUI starter, GPU preflight script and VRAM cheat sheet

Want the free starters in one place offline? The free [HPC, GPU & AI Infra Quick-Reference Starter Pack ($0)](https://mshew001.gumroad.com/l/hpc-gpu-starter-pack) bundles the reference sheets from the starter repos into a 17-page PDF handbook, along with the scripts.

All four earlier kits are in the [Complete HPC, GPU & Private AI Infrastructure Bundle](https://mshew001.gumroad.com/l/vilpea) for $89 ($136 if bought separately).
