# basalt-k3s-timeslice

Two stock [Basalt](https://github.com/jesdga95/basalt) instances of **Qwen4-35B-A3B (NVFP4)**, each at **262,144 tokens of context**, sharing one **RTX 5090 (32 GB)** through NVIDIA **time-slicing** on **K3s**.

Built from the guide at <https://www.reddit.com/r/LocalLLaMA/comments/1ygsep0/> (stock Basalt main, no fork) and Basalt's own docs (`docs/configuration`, `docs/models/qwen4-35b-a3b.md`, `docs/running.md`).

**Status: untested on the target box.** Nothing here has been run on a 5090. Every number below is from the guide or the Basalt docs, or is marked as an estimate. The guide's measurements were one conversation on one 16 GB 5080, not two instances on a shared card.

## Architecture

```
Proxmox host (128 GB RAM, Core Ultra 7 265KF, RTX 5090)
└─ VM (GPU passthrough, >= 104 GB RAM, ballooning OFF, >= 18 vCPU)
   └─ K3s (single node, nvidia runtime)
      ├─ nvidia-device-plugin, time-slicing: 1 GPU -> 2 x nvidia.com/gpu
      ├─ PV/PVC  /var/lib/basalt/models  (ReadOnlyMany, ONE 34 GB pack on disk)
      ├─ Deployment basalt-a  CPUs 0-3,8-12   expert-cache N   :8080
      └─ Deployment basalt-b  CPUs 4-7,13-17  expert-cache N   :8080
```

Both pods mount the same pack read-only, so the 34 GB file is stored once. Each pod still loads its own copy of the hot experts and n-gram table into RAM and VRAM. The engine reads the pack in place, so there is no per-pod copy on disk.

Per pod (`k8s/30-*.yaml`, `k8s/31-*.yaml`): `kv int8`, `max-context 262144`, `max-running 1`, `fit-max-tokens true`, `ple-io ram`, `vram-reserve-mib 256`, `pool-workers 5`, one `nvidia.com/gpu` slice.

## Read this before building

1. **No VRAM isolation.** Time-slicing shares the GPU by time, not memory. Neither K3s nor the plugin can cap a pod's VRAM. If one instance grows (a long prompt, a request's scratch), it can take memory the other needs and one of them gets an out-of-memory error.
2. **VRAM is split by configuration, not enforcement.** Basalt's `expert-cache: auto` takes everything free after weights, KV and reserve. If A starts first on `auto`, it takes nearly the whole card and B fails to load. So the expert cache must be set to a fixed count in both configs. The docs say a count is "honoured exactly or the start is refused" (never silently trimmed), which is what you want here. The bring-up below finds the number. I could not compute it from the docs: they give no experts-per-GiB figure.
3. **Speed halves under concurrent load.** Two processes on one GPU alternate. One busy instance is near single-instance speed. Two busy at once get roughly half each, plus context-switch cost. The guide's 322 tok/s at 186K was one instance with the whole card. Expect less per instance here. Aggregate throughput does not go up.
4. **Each instance has less VRAM than the guide's 16 GB card.** Half of a 5090 is not a 5080: each CUDA context and the reserve come out of its half. Less VRAM means fewer experts cached on the GPU, so more streaming from RAM, so slower decode. By how much is not in the thread. The 5090's wider memory bus helps. Not measured.
5. **Context cost.** Qwen4-35B-A3B is a hybrid model, so KV at 262K with `int8` is small next to 16 GB. That is an estimate from the model structure, not a figure in the docs. The docs recommend `--kv int8` for this model.
6. **RAM: about 68 GB total.** Per instance with `ple-io ram`: 17.4 GB page-locked experts + 10.7 GB n-gram table + ~5 GB buffers = ~34 GB (from the guide). 2 x 34 = **~68 GB**. Without `ple-io ram` (the table read from SSD) it is ~23 GB each, ~46 GB total, at some speed cost. Also add 4 GiB per instance of checkpoint pool (default `checkpoint-pool-mib 4096`, page-locked, the docs say it is capped by what RAM is left). Pod memory limit is set to 44 GiB each.
7. **Proxmox VM must cover it.** Give the VM at least ~104 GB (68 + 8 checkpoint pools + OS + page cache headroom), more if you can. **Page-locked RAM cannot be ballooned or swapped**, and GPU passthrough already pins the VM's RAM, so turn ballooning off. If the VM is smaller than the pods need, Basalt shrinks its RAM tiers (`RAM floor` in the log) and goes slower, or the pod is killed.
8. **Display on the 5090.** The 265KF has no iGPU. If anything uses the 5090 for display, the driver keeps VRAM for it. In a passthrough VM with no monitor attached this does not apply. The guide used `vram-reserve-mib 200` on a headless card. This repo uses 256 because two contexts share the card. Basalt's floor on Linux is 128.
9. **`ple-io ram` locks the table once per instance.** On Linux the GPU driver holds that lock, so `ulimit -l` does not cap it (Basalt docs).
10. **Stock engine in a container is not what the guide measured.** The Basalt docs say benchmark numbers describe native runs, not the container.

Because of 1 to 4, the simpler route is still **one instance with `max-running 2`**: RAM is spent once and there is no card split. This repo exists because you chose time-slicing, and it is a fair way to A/B two configs or models.

## CPU split (Core Ultra 7 265KF: 8 P + 12 E, 20 threads, no hyperthreading)

What the guide and docs say about CPU load: experts that do not fit in VRAM are streamed from RAM and some prompt-read work runs on the CPU (`prefill-cpu-share` is documented for Flash-Next only, so how much the Qwen4 path uses it is an assumption). Basalt picks `pool-workers` itself as "P-cores minus one plus half the E-cores", and on hybrid CPUs that auto rule sees every core on the machine. Two instances would each assume the whole CPU and fight each other. So set `pool-workers` explicitly and pin each pod.

Assumptions: Linux numbers P-cores 0-7 and E-cores 8-19 on this chip (check with `scripts/probe-cpus.sh`), and the VM sees all 20 CPUs.

| | CPUs | P | E | `pool-workers` |
|---|---|---|---|---|
| basalt-a | `0-3,8-12` | 4 | 5 | 5 |
| basalt-b | `4-7,13-17` | 4 | 5 | 5 |
| OS / K3s / Proxmox host | `18-19` | 0 | 2 | |

- 4P + 5E per pod gives each pod the same mix. 2 E-cores stay free for the OS, kubelet, the HTTP server and the VM's own I/O. Giving each pod 6 E-cores (4P+6E) would leave nothing for the OS and you would see stalls on the busy instance.
- `pool-workers 5` follows Basalt's own rule applied to a pod's share: P-cores minus one (3) plus half the E-cores (2.5, rounded to 2), plus a little. The remaining CPUs in the pod's set are for the host thread and CUDA driver threads.
- Pinning is done with `taskset` in the container entrypoint (`CPUSET` env var in each Deployment). The pods request `cpu: 9` but have no CPU limit, so they stay Burstable. This is on purpose: the kubelet's **static CPU manager policy cannot choose P versus E cores**. It hands out the lowest free IDs, so pod A would get CPUs 0-7 (all P) and pod B all E-cores. If you still want the static policy, set `--cpu-manager-policy=static` with `--reserved-cpus=18-19` and make the pods Guaranteed (equal integer requests and limits), but then give up controlling which cores each gets.
- **Proxmox caveat:** in a VM, "CPU 0-7 are the P-cores" is true only if the hypervisor maps vCPUs in host order, and Proxmox's `affinity` option pins the whole VM to a set of host CPUs, not each vCPU to a specific one. Run `scripts/probe-cpus.sh` inside the VM. If the P/E order is not visible there, either run K3s on the Proxmox host or in an LXC container (exact), or accept a plain split of 10 vCPUs per pod and leave 0 pinned by type.
- Time-slicing means the CPU side overlaps: while one instance holds the GPU the other can still stream experts and read its prompt on its CPUs. That overlap is what the dedicated CPU sets protect.

## Install

On the K3s node (NVIDIA driver R580+ with CUDA 13 on the host or in the passthrough VM, `nvidia-container-toolkit` installed **before** k3s starts so k3s registers the `nvidia` runtime):

```sh
./scripts/probe-cpus.sh              # confirm the CPU map, edit CPUSET in k8s/3*.yaml if needed
./scripts/build-image.sh             # stock Basalt main -> basalt:local in k3s containerd (needs docker)
./scripts/bring-up.sh install        # device plugin (2 slices), pack download, secret, both Deployments at 0 replicas
```

## Staged bring-up

Do not start both at once. Watch the card between steps.

1. **Calibrate with one instance.** `./scripts/bring-up.sh a`. A starts alone with `expert-cache: auto`. Read the log lines it prints (expert cache count, `VRAM reserve`, slots, `RAM floor`) and `nvidia-smi`. Confirm `max-context 262144` loaded and that RAM used is about 34 GB (`free -g`). Run one request and note tok/s: that is your single-instance baseline.
2. **Fix the VRAM split.** Take the expert-cache count A printed and set about half of it as `"expert-cache": <N>` in `basalt-config-a` and `basalt-config-b` (ConfigMaps in `k8s/30-*`, `k8s/31-*`). Leave a margin: the cache is not the only VRAM user, and the other instance's CUDA context and request scratch need room. `kubectl apply` both files, then restart A: `kubectl -n basalt scale deploy/basalt-a --replicas=0`, then `--replicas=1`. Check `nvidia-smi`: A should now use roughly half the card.
3. **Add the second.** `./scripts/bring-up.sh b`. B should load into the other half. If B is refused, the log says what it needed and what was free: lower `expert-cache` on both a notch. If A is killed, the card was over-committed: lower it further.
4. **Test.** `./scripts/bring-up.sh test`. Sends one request to A alone, then A and B together. Expect the concurrent times to be longer. Watch `nvidia-smi` and `free -g` during it and again after a long-context request on each (the case most likely to push the card over).
5. **Only then** use both. Keep `nvidia-smi dmon` or the Basalt stats page open the first day.

## Files

| Path | What |
|---|---|
| `k8s/00-namespace.yaml` | Namespace `basalt`, RuntimeClass `nvidia` |
| `k8s/10-nvidia-device-plugin-timeslicing.yaml` | Device plugin through k3s's Helm controller, `replicas: 2` |
| `k8s/20-models-volume.yaml` | hostPath PV + read-only PVC for the single pack copy |
| `k8s/25-download-pack-job.yaml` | One-time `hf download` of `Qwen4-35B-A3B-NVFP4.basalt` |
| `k8s/30-basalt-a.yaml`, `k8s/31-basalt-b.yaml` | ConfigMap, Deployment (starts at 0 replicas), Service per instance |
| `scripts/` | `build-image.sh`, `probe-cpus.sh`, `bring-up.sh` |

## Not verified

- No manifest has been applied to a cluster. YAML syntax is checked; behaviour is not.
- The Helm chart is unpinned. The chart's values (`config.map`) were written from memory of its documented layout, so check them against the chart's values file when you install.
- Whether the API-key `Authorization` header and `/v1/models` behave as shown in the guide was not tested (readiness uses a TCP check instead).
- Config key names come from Basalt's configuration table (`max-context`, `kv`, `ple-io`, `vram-reserve-mib`, `expert-cache`, `pool-workers`, `fit-max-tokens`, `max-running`). `expert-cache` and `pool-workers` are engine settings; check that the 262144 run on a half-card accepts a count after calibration.
- How the guide's 186K to 223K context numbers translate to 262K is not shown in the thread.
