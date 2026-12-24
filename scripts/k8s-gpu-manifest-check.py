#!/usr/bin/env python3
"""k8s-gpu-manifest-check.py: static checks for common GPU workload mistakes.

Reads Kubernetes YAML (files or folders) and looks for production footguns in
pods that request NVIDIA GPUs:

  FAIL  GPU requests and limits differ, or GPUs are requested without a limit
  FAIL  nvidia.com/gpu is not a whole number
  WARN  pod requests GPUs but does not tolerate the nvidia.com/gpu taint
  WARN  GPU container has no CPU or memory limits
  WARN  GPU container has no memory request
  WARN  inference container (vLLM, TGI, Triton, and similar) has no readiness probe
  WARN  inference container has no startup probe (slow model loads get killed)
  WARN  container uses 2 or more GPUs, or tensor parallelism, without a
        memory-backed emptyDir mounted at /dev/shm
  WARN  GPU container has no memory limit, so a host RAM leak is not contained
  INFO  Deployment with GPU pods has no PodDisruptionBudget in the same files
  INFO  image tag is missing or "latest"

Only reads files. Needs Python 3.8+ and PyYAML (pip install pyyaml).

Exit codes: 0 = no failures or warnings, 1 = warnings only, 2 = failures,
            3 = usage error, missing PyYAML, or unreadable/invalid YAML.

Part of the Kubernetes GPU Cluster & Inference Ops Kit by Minda Shewangizaw.
"""
import argparse
import os
import sys

try:
    import yaml
except ImportError:  # pragma: no cover
    sys.stderr.write("PyYAML is required: pip install pyyaml\n")
    sys.exit(3)

VERSION = "1.0"

WORKLOAD_KINDS = {
    "Pod", "Deployment", "StatefulSet", "DaemonSet", "ReplicaSet",
    "Job", "CronJob", "ReplicationController",
}
INFERENCE_HINTS = (
    "vllm", "text-generation-inference", "tgi", "triton", "tensorrt",
    "sglang", "text-embeddings-inference", "lorax", "lmdeploy", "ollama",
)
GPU_TAINT_KEYS = ("nvidia.com/gpu",)


def is_gpu_key(key):
    return key == "nvidia.com/gpu" or key.startswith("nvidia.com/mig-")


def gpu_amount(resources, section):
    total = 0
    values = (resources or {}).get(section) or {}
    for key, val in values.items():
        if is_gpu_key(str(key)):
            try:
                total += int(str(val))
            except ValueError:
                total += -1000  # marker for a bad value, reported separately
    return total


def pod_spec_of(doc):
    """Return (pod_spec, replicas_kind) for a workload document, else None."""
    kind = doc.get("kind")
    spec = doc.get("spec") or {}
    if kind == "Pod":
        return spec
    if kind in ("Deployment", "StatefulSet", "DaemonSet", "ReplicaSet", "ReplicationController", "Job"):
        return ((spec.get("template") or {}).get("spec")) or {}
    if kind == "CronJob":
        job = ((spec.get("jobTemplate") or {}).get("spec")) or {}
        return ((job.get("template") or {}).get("spec")) or {}
    return None


class Finding:
    def __init__(self, level, path, obj, rule, message):
        self.level = level
        self.path = path
        self.obj = obj
        self.rule = rule
        self.message = message


def load_docs(paths):
    docs = []
    errors = []
    files = []
    for p in paths:
        if os.path.isdir(p):
            for root, _, names in os.walk(p):
                for n in sorted(names):
                    if n.endswith((".yaml", ".yml")):
                        files.append(os.path.join(root, n))
        elif os.path.isfile(p):
            files.append(p)
        else:
            errors.append(f"not found: {p}")
    for f in files:
        try:
            with open(f, encoding="utf-8") as fh:
                for d in yaml.safe_load_all(fh):
                    if isinstance(d, dict) and d.get("kind"):
                        if d.get("kind") == "List":
                            for item in d.get("items") or []:
                                if isinstance(item, dict):
                                    docs.append((f, item))
                        else:
                            docs.append((f, d))
        except (OSError, yaml.YAMLError) as exc:
            errors.append(f"{f}: {exc}")
    return docs, errors, files


def tolerates_gpu_taint(pod):
    for t in pod.get("tolerations") or []:
        key = t.get("key")
        op = t.get("operator", "Equal")
        if op == "Exists" and not key:
            return True  # tolerates everything
        if key in GPU_TAINT_KEYS:
            return True
    return False


def has_shm_mount(pod, container):
    shm_vols = set()
    for v in pod.get("volumes") or []:
        ed = v.get("emptyDir")
        if ed is not None and str(ed.get("medium", "")).lower() == "memory":
            shm_vols.add(v.get("name"))
    for m in container.get("volumeMounts") or []:
        if m.get("mountPath") == "/dev/shm" and m.get("name") in shm_vols:
            return True
    return False


def container_args_text(c):
    parts = []
    for field in ("command", "args"):
        for a in c.get(field) or []:
            parts.append(str(a))
    return " ".join(parts)


def tensor_parallel_size(c):
    text = container_args_text(c).replace("=", " ").split()
    for i, tok in enumerate(text):
        if tok in ("--tensor-parallel-size", "-tp") and i + 1 < len(text):
            try:
                return int(text[i + 1])
            except ValueError:
                return 1
    for e in c.get("env") or []:
        pass
    return 1


def looks_like_inference(doc, c):
    image = str(c.get("image", "")).lower()
    if any(h in image for h in INFERENCE_HINTS):
        return True
    meta = doc.get("metadata") or {}
    name = str(meta.get("name", "")).lower()
    labels = " ".join(str(v).lower() for v in (meta.get("labels") or {}).values())
    if doc.get("kind") in ("Deployment", "StatefulSet") and (
        "inference" in name or "vllm" in name or "inference" in labels
    ):
        return True
    return False


def pdb_targets(docs):
    """Return list of (namespace, matchLabels) for PodDisruptionBudgets."""
    out = []
    for _, d in docs:
        if d.get("kind") == "PodDisruptionBudget":
            ns = (d.get("metadata") or {}).get("namespace", "default")
            sel = ((d.get("spec") or {}).get("selector") or {}).get("matchLabels") or {}
            out.append((ns, sel))
    return out


def covered_by_pdb(doc, pdbs):
    meta = doc.get("metadata") or {}
    ns = meta.get("namespace", "default")
    labels = (((doc.get("spec") or {}).get("template") or {}).get("metadata") or {}).get("labels") or {}
    for pns, sel in pdbs:
        if pns == ns and sel and all(labels.get(k) == v for k, v in sel.items()):
            return True
    return False


def check_workload(path, doc, pdbs, findings):
    pod = pod_spec_of(doc)
    if pod is None:
        return False
    kind = doc.get("kind")
    meta = doc.get("metadata") or {}
    obj = f"{kind}/{meta.get('name', '<unnamed>')}"
    containers = list(pod.get("containers") or [])
    inits = list(pod.get("initContainers") or [])

    def add(level, rule, msg):
        findings.append(Finding(level, path, obj, rule, msg))

    gpu_containers = []
    for c in containers + inits:
        res = c.get("resources") or {}
        lim = gpu_amount(res, "limits")
        req = gpu_amount(res, "requests")
        if lim != 0 or req != 0:
            gpu_containers.append((c, req, lim))
    if not gpu_containers:
        return False

    if not tolerates_gpu_taint(pod):
        add("WARN", "gpu-toleration",
            "no toleration for nvidia.com/gpu. Stays Pending if GPU nodes are tainted")

    for c, req, lim in gpu_containers:
        cname = c.get("name", "<container>")
        res = c.get("resources") or {}
        limits = res.get("limits") or {}
        requests = res.get("requests") or {}

        if req <= -1000 or lim <= -1000:
            add("FAIL", "gpu-whole-number", f"container '{cname}': GPU request or limit is not a whole number")
            continue

        gpu_limits = {k: v for k, v in limits.items() if is_gpu_key(str(k))}
        gpu_reqs = {k: v for k, v in requests.items() if is_gpu_key(str(k))}
        if gpu_reqs and not gpu_limits:
            add("FAIL", "gpu-limit-missing",
                f"container '{cname}': requests {gpu_reqs} but sets no GPU limit")
        elif gpu_reqs and gpu_limits:
            for key in set(gpu_reqs) | set(gpu_limits):
                if str(gpu_reqs.get(key, gpu_limits.get(key))) != str(gpu_limits.get(key, gpu_reqs.get(key))):
                    add("FAIL", "gpu-request-limit-mismatch",
                        f"container '{cname}': {key} request {gpu_reqs.get(key)} != limit {gpu_limits.get(key)}. "
                        "GPU requests and limits must be equal.")

        gpus = lim if lim > 0 else req

        if "memory" not in limits:
            add("WARN", "memory-limit",
                f"container '{cname}': no memory limit")
        if "memory" not in requests:
            add("WARN", "memory-request",
                f"container '{cname}': no memory request, so host RAM isn't reserved")
        if "cpu" not in limits and "cpu" not in requests:
            add("WARN", "cpu-resources",
                f"container '{cname}': no CPU request or limit")

        image = str(c.get("image", ""))
        if image and ("@" not in image) and (":" not in image.rsplit("/", 1)[-1] or image.endswith(":latest")):
            add("INFO", "image-tag", f"container '{cname}': image '{image}' is untagged or latest")

        tp = tensor_parallel_size(c)
        if (gpus >= 2 or tp >= 2) and not has_shm_mount(pod, c):
            add("WARN", "shm-dev-shm",
                f"container '{cname}': {max(gpus, tp)} GPUs or tensor parallel size {tp}, but no memory-backed /dev/shm")

        if looks_like_inference(doc, c) and kind in ("Deployment", "StatefulSet", "Pod"):
            if not c.get("readinessProbe"):
                add("WARN", "readiness-probe",
                    f"container '{cname}': inference container without a readinessProbe")
            if not c.get("startupProbe"):
                add("WARN", "startup-probe",
                    f"container '{cname}': inference container without a startupProbe")

    if kind in ("Deployment", "StatefulSet"):
        replicas = (doc.get("spec") or {}).get("replicas", 1)
        if not covered_by_pdb(doc, pdbs):
            add("INFO", "pdb",
                f"no PodDisruptionBudget in the checked files selects this workload")
    return True


def use_color():
    return sys.stdout.isatty() and not os.environ.get("NO_COLOR")


COLORS = {"FAIL": "\033[31m", "WARN": "\033[33m", "INFO": "\033[36m", "PASS": "\033[32m"}


def paint(level, text):
    if use_color():
        return f"{COLORS[level]}{text}\033[0m"
    return text


def main(argv=None):
    ap = argparse.ArgumentParser(
        description="Static checks for common GPU workload mistakes in Kubernetes YAML.")
    ap.add_argument("paths", nargs="+", help="YAML files or folders")
    ap.add_argument("--strict", action="store_true", help="treat warnings as failures (exit 2)")
    ap.add_argument("--version", action="version", version=f"k8s-gpu-manifest-check.py {VERSION}")
    args = ap.parse_args(argv)

    docs, errors, files = load_docs(args.paths)
    if errors:
        for e in errors:
            sys.stderr.write(f"error: {e}\n")
        return 3

    pdbs = pdb_targets(docs)
    findings = []
    checked = 0
    for path, doc in docs:
        if doc.get("kind") in WORKLOAD_KINDS:
            if check_workload(path, doc, pdbs, findings):
                checked += 1

    print(f"k8s-gpu-manifest-check v{VERSION}: {len(files)} file(s), {len(docs)} object(s), "
          f"{checked} GPU workload(s)")
    print("-" * 62)

    order = {"FAIL": 0, "WARN": 1, "INFO": 2}
    findings.sort(key=lambda f: (f.path, f.obj, order[f.level], f.rule))
    current = None
    for f in findings:
        head = f"{f.path}: {f.obj}"
        if head != current:
            print(head)
            current = head
        print(f"  {paint(f.level, '[%-4s]' % f.level)} {f.rule:<20} {f.message}")

    if checked == 0:
        print("No workloads that request NVIDIA GPUs were found.")
    elif not findings:
        print(paint("PASS", "No problems found."))

    n_fail = sum(1 for f in findings if f.level == "FAIL")
    n_warn = sum(1 for f in findings if f.level == "WARN")
    n_info = sum(1 for f in findings if f.level == "INFO")
    print("-" * 62)
    if n_fail or (args.strict and n_warn):
        result, rc = "FAIL", 2
    elif n_warn:
        result, rc = "WARN", 1
    else:
        result, rc = "PASS", 0
    print(f"Result: {paint(result, result)} ({n_fail} fail, {n_warn} warn, {n_info} info)")
    return rc


if __name__ == "__main__":
    sys.exit(main())
