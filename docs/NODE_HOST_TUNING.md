# Node OS and Proxmox Host Tuning — Runbook

Network and performance tuning for the Ubuntu 26.04 k3s VM and the Proxmox VE host,
with the commands to apply each change, the evidence behind it, and its risks.

**Expectation.** At this site's traffic none of these is a large win. The big ones are
already in place: kube-proxy replacement, Cilium eBPF host routing with BBR/fq,
uncapped-CPU Burstable QoS with `taskflow-critical` priority for the backend,
PostgreSQL on Proxmox CSI (`proxmox-csi-db`) and the JVM sizing fixes
(`PERFORMANCE.md`). What remains is mostly latency, reliability and edge cases.
Measure before and after (§5) rather than assuming a gain.

---

## Status (2026-11-03)

**Done and verified:** everything in §2 marked Done; host swappiness 10, HA services off,
`rpcbind` masked, Wi-Fi driver blacklisted, `discard=on` on every CSI disk (§4.2, §4.5); the
SSD write reduction (thin pool 122 → 28.6 GB/day): VictoriaMetrics 1m flush, Flux in-memory
builds, leader-election leases at 15s including the Cilium L2 lease (renewTime 10:50:15 →
10:50:30, §4.5); falcosidekick memory limit 128 → 256 Mi (both replicas were OOM-killed at
128 Mi right after the reboot; the new pods run with 0 restarts, `falco/release.yaml`).

**Open:** 24 h SSD write measurement (`Data Units Written` delta), SMART self-tests,
notification target, SSH key-only, web UI 2FA, `lm-sensors`, backups (REL-02); details at the
end of §4.5.

## Live baseline (verified 2026-12-22)

The [VM module](../modules/proxmox/main.tf) configures the Proxmox VM.
The [cloud-init template](../modules/proxmox/templates/cloud-init.yaml.tftpl) configures
new guests on first boot and then disables cloud-init. Updating the template does not
reconfigure the running guest. The physical Proxmox host is maintained separately (§4).

| Layer | Verified live setting | How it is managed |
|---|---|---|
| Proxmox host | PVE 9.3.1; `performance` CPU governor, KSM active, swappiness `10`, HA services disabled, `rpcbind` masked, weekly trim | Host settings; verification and rationale in §4 |
| VM 900 (`k3s-node-01`) | 10 host-type vCPUs, 12 GiB RAM (balloon target also 12 GiB), 100 GiB root disk, `vmbr0` with 10 virtio queues and NIC firewall off | VM module; the deployed OpenTofu inputs override the six-core default |
| VM disks | `virtio-scsi-single`; root disk uses `io_uring` and `cache=none`; all attached disks use IOThread, SSD emulation and discard. CSI disks use `backup=0` | Root disk from the VM module; PVC disks from Proxmox CSI (§4.2) |
| Guest OS | Ubuntu 26.04, no swap, THP `madvise`, qemu guest agent active, `serial-getty@ttyS0` masked | Cloud-init sets swap, the guest agent and the serial getty; THP is the Ubuntu default |
| Guest network and I/O | BBR with `fq`; MTU probing `1`; virtio disks use the `none` scheduler in the guest | Cilium configures BBR/`fq`; cloud-init sets MTU probing and the udev rule. The live guest also repeats the MTU probing and core-dump settings in `/etc/sysctl.d/90-tuning.conf`. |
| Guest root mount | ext4 with `discard,commit=30` in `/etc/fstab` | Live-only; the template doesn't set these options. `commit=30` lengthens the interval between ext4 journal commits. |
| Guest file table | `fs.file-max=2097152` from `/etc/sysctl.d/99-kubernetes.conf` | Live-only; the current template leaves this setting to the OS. See §3.7. |
| Guest journal | `SystemMaxUse=100M` | Same cap in both: the live node uses `/etc/systemd/journald.conf`; new nodes use `/etc/systemd/journald.conf.d/10-size.conf`. |
| K3s / kubelet | `v1.37.4+k3s1`; 90s/20s graceful shutdown; image GC at 75%/65% with a 7-day age limit; memory eviction at 200 MiB hard and 600 MiB soft for 90s; inode eviction at 5% free | Live K3s is upgraded in place (§3.8); the kubelet drop-ins match cloud-init (§§3.4, 3.5, 3.7). |

## 1. What is already tuned (no action)

| Layer | Setting | Where |
|---|---|---|
| VM | CPU type `host`, `virtio-scsi-single` + IOThread, `ssd`, `discard`, virtio RNG, balloon fixed (`floating = dedicated`) | `modules/proxmox/main.tf` |
| VM | Proxmox firewall off for the NIC (no extra `fwbr` bridge) | provider default |
| Node | inotify, `fs.aio-max-nr`, swap off, journald capped at 100 MB | cloud-init snippet |
| Node | `fs.file-max` | The current snippet leaves the OS default; the live guest still has the legacy 2097152 override. |
| Node | `vm.max_map_count = 1048576` | Ubuntu (`/usr/lib/sysctl.d/55-map-count.conf`); the snippet no longer lowers it to 262144 |
| Node | `default_qdisc=fq`, `tcp_congestion_control=bbr`, `tcp_slow_start_after_idle=0`, 4096 backlogs | Cilium bandwidth manager |
| Node | `kernel.panic=10`, `kernel.panic_on_oops=1`, `vm.overcommit_memory=1` | kubelet (`protectKernelDefaults: false`) |
| Storage | `proxmox-csi` (writethrough) and `proxmox-csi-db` (`cache: none`, `noatime`) classes | `gitops/infrastructure/controllers/proxmox-csi/release.yaml` |

---

## 2. Changes, ranked by impact

| # | Change | Layer | Benefit | Risk | Verdict |
|---|---|---|---|---|---|
| 1 | CPU governor `performance` | Host | The only change that touches every request: no frequency ramp-up latency | More idle power and heat; thermal throttling on small fanless hosts can cancel it | Already set on this host (`amd-pstate-epp`, governor and EPP `performance`, 2026-11-03) |
| 2 | `net.ipv4.tcp_mtu_probing = 1` | Node | Prevents stalls of Cloudflare → Envoy connections when PMTU ICMP is dropped (PPPoE/DS-Lite uplinks) | None known; only activates after a black hole is detected | Done (in Terraform) |
| 3 | Proxmox VE 8 → 9 | Host | Security support (PVE 8 is past end of life), newer kernel/KVM | Major Debian upgrade | Done: host runs PVE 9.2 (kernel 7.0), checked 2026-11-03 (§4.4) |
| 4 | virtio-net multiqueue (`queues = cpu_cores`) | VM | RX/TX softirq over all vCPUs; one `fq` leaf per queue. Only matters when one vCPU saturates on network work | NIC hot-replug on apply (short outage); slightly more CPU per packet | Done 2026-11-03 (`Combined: 10`, `mq` + per-queue `fq`) |
| 5 | KSM off | Host | Frees host CPU — only if `ksmtuned` is actually scanning (it starts below ~20 % free RAM) | If host RAM is tight, memory use rises and the host may swap | **Keep KSM on here**: on the 15 GiB host it merged ~370 MiB with a 14 GiB VM (2026-11-03) |
| 6 | Microcode | Host | Stability and security, not speed | Rare regressions; mitigations can cost a little speed | Already installed (`amd64-microcode`) |
| 7 | HA services off (standalone) | Host | Fewer small writes to the boot SSD | Must be re-enabled before clustering | Done on this host (2026-11-03, §4.2) |
| 8 | Disable the iSCSI (`iscsid`, `open-iscsi`) and multipath units, snapd and motd-news (packages stay installed) | Node | Tiny: fewer daemons, tens of MB RAM | Re-enable if NFS/iSCSI storage is added; snaps (e.g. Livepatch) stop working | Done (in Terraform) |
| 9 | Guest I/O scheduler `none` (udev rule) | Node | Probably none: the kernel already picks `none` for multi-queue disks; the rule pins it | On a single-queue disk the guest loses read/write prioritisation (minor) | Done (in Terraform); harmless |
| 10 | Remove `net.bridge.bridge-nf-call-*` | Node | Cleanup; Cilium has no bridge on the pod path | None | Done (in Terraform) |
| 11 | `kernel.core_pattern = \|/bin/false` | Node | Prevents disk fill: the node had the relative pattern `core` (systemd `10-coredump-debian.conf`) and k3s runs with `LimitCORE=infinity`, so a crashing container writes a full core file (JVM ~2 GiB into its writable layer, PostgreSQL into its PVC) | No core dumps for debugging; set a path temporarily when needed | Done (in Terraform) |
| 12 | Drop `vm.max_map_count = 262144` | Node | Keeps Ubuntu's higher default (1048576) instead of lowering it | None | Done (in Terraform) |
| 13 | Graceful node shutdown (kubelet drop-in, 90s / 20s) | Node | Reliability: on a Proxmox shutdown or reboot, pods stop within their grace periods (Postgres checkpoints instead of crash recovery, backend drains) | Shutdown/reboot takes up to 90s longer; unattended-upgrades' 30s logind cap must be masked | Done (in Terraform; live node 2026-11-03), verified on the 2026-11-03 reboot |
| 14 | Kubelet image GC: `imageMaximumGCAge: 168h`, thresholds 75 % / 65 % | Node | Prevents root-disk exhaustion: with the defaults (85 %/80 %, no age limit) GC never ran and containerd reached 68 GB of 96 GB (269 images, 2026-11-03). At ~90 % the kubelet evicts pods, a full outage on one node | Images of idle CronJobs/Jobs are re-pulled after a week | Done (in Terraform) |
| 15 | Mask `serial-getty@ttyS0` | Node | The cloud image's serial getty fails without a serial port and restarted every ~10s (623 times in ~1h45m), five journal entries each: most of journald's ~4 GB/day of writes | No serial login (there is no serial port; add `serial0` to the VM if a `qm terminal` console is wanted) | Done (in Terraform; live node 2026-11-03) |

### Host memory (finding 2026-11-03)

The host has 15 GiB of RAM and VM 900 was given 14 GiB (`memory = balloon = 14336`). The host had
241 MiB available, 2.2 GiB in swap at `vm.swappiness = 60`, and KSM merging ~370 MiB. Guest
memory the host has swapped out stalls the VM on disk I/O, which outweighs every other tweak in
this document. In order of effect:

1. **More RAM in the host** (the Ryzen 5 7430U board takes DDR4 SO-DIMMs). Removes the problem.
2. **Smaller VM: 12 GiB** (`memory_size` default 12288). Applied 2026-11-03: the guest has
   11 GiB, with the NIC multiqueue change in the same reboot. Host afterwards: 2.1 GiB available (was 241 MiB),
   swap in use 887 MiB (was 2.2 GiB).
3. **Host `vm.swappiness = 10`** (§4.2): done 2026-11-03.
4. **Keep KSM on**; HA services stopped (§4.2): done 2026-11-03.

Sizing data (2026-11-03, at 14 GiB):

| Measure | Value |
|---|---|
| Host swap by process | `kvm` 661 MiB; the rest is idle Proxmox Perl daemons (harmless) |
| Guest `free` | 7.7 GiB used, 5.0 GiB page cache, 6.0 GiB available |
| Pod working set (`kubectl top node`) | 7935 Mi |
| Pod memory requests / limits | 8650 Mi / 27978 Mi (66 % / 215 % of allocatable) |

At 12 GiB, allocatable is about 10.5 GiB after kube/system reservations and the hard memory
eviction threshold in §3.7. Check `kubectl describe node ubuntu` and the current backend
memory request before changing VM sizing: there must be room for a backend surge pod.

Do not run `swapoff -a` on the host to pull swapped pages back: it needs as much free RAM as
swap in use, and the OOM killer may pick the VM.

Ballooning is not the answer for Kubernetes: shrinking the guest under the kubelet's feet
invalidates its allocatable memory and leads to OOM kills.

### Conditional host changes (only if a check finds the problem)

| Change | Do it when | Otherwise |
|---|---|---|
| ZFS ARC cap | Host uses ZFS and is short on RAM | Too small hurts ZFS reads; PVE 8.1+ installers already cap ARC at 10 % of RAM |
| Host `vm.swappiness = 10` | Host has swap and swaps | No effect |
| Larger NIC ring buffers | `ethtool -S` shows RX drops/misses | Adds queueing delay |
| `ethtool -K <nic> tso off gso off` | Kernel log shows e1000e/igb "Detected Hardware Unit Hang" | Costs CPU and throughput |

### Deliberately not done

| Change | Why not |
|---|---|
| Rely on apport for core dumps | On the live node `kernel.core_pattern` was the plain `core` from systemd's `10-coredump-debian.conf`, and `sysctl --system` re-applies it over any pipe apport sets. Item 11 sets the pattern explicitly instead |
| Duplicate `kernel.panic*` sysctls | The kubelet already sets them |
| `aio=native` on disks | Blockbridge's benchmark warns it can block on thin LVM; keep the `io_uring` default with an IOThread (§6) |
| 1 GiB hugepages | Small TLB gain; memory is reserved, KSM cannot merge it, and the VM fails to start if pages are not free |
| kubelet `cpu-manager-policy=static` | Only Guaranteed pods with whole-CPU requests get exclusive cores: the backend (Burstable, 500m request, no CPU limit) would need e.g. 2 CPUs as request = limit, which squeezes every other pod onto the remaining cores; a botched switch leaves kubelet unable to start |
| `machine = "q35"` | Reboot and changed virtual PCI layout for a minor gain |
| Smaller `vm.dirty_*` limits | Can slow bulk writes (image pulls); measure first |
| 64 MiB `rmem`/`wmem`, `somaxconn` 65535, `tcp_fastopen` | Sized for 10 GbE/QUIC; see `reports/NETWORK_REVIEW_2026-10.md` §2.5 |
| `mitigations=off` | The node is internet-facing |
| `linux-kvm` kernel | May lack modules Cilium needs |

---

## 3. Ubuntu k3s node

### 3.1 In Terraform (new nodes)

`modules/proxmox/templates/cloud-init.yaml.tftpl` carries items 2, 4 and 8–15, and the kubelet memory eviction
thresholds, `disable-helm-controller`, the API audit log and `disabled-metrics` of §3.7. The cloud-init snippet
is in `ignore_changes` (`reports/REMEDIATION_PLAN_2026-10.md` REL-00), so it only
reaches newly built nodes. The running node needs §3.2, the NIC change needs §3.3, and the
k3s settings need §3.7.

### 3.2 Running node — no downtime (do this first)

```bash
ssh ubuntu@192.168.50.55
```

Check the current state. If `snap list` shows a snap you use (e.g. `canonical-livepatch`),
leave snapd out of the disable command below. If `findmnt` prints anything, keep iSCSI/NFS.

```bash
ethtool -l eth0; cat /sys/block/sd*/queue/scheduler; sysctl net.ipv4.tcp_mtu_probing; snap list; findmnt -t nfs,nfs4,iscsi
```

MTU probing, and remove the leftover bridge sysctls:

```bash
printf 'net.ipv4.tcp_mtu_probing = 1\nkernel.core_pattern = |/bin/false\n' | sudo tee /etc/sysctl.d/90-tuning.conf && sudo sed -i '/bridge-nf-call/d; /vm.max_map_count/d' /etc/sysctl.d/99-kubernetes.conf && sudo sysctl -p /etc/sysctl.d/90-tuning.conf && sudo sysctl -w vm.max_map_count=1048576
```

Use `sysctl -p <file>`, not `sysctl --system`, on a running node. `--system` re-applies every
file: Ubuntu's `55-bufferbloat.conf` sets `net.core.default_qdisc` back to `fq_codel` over
Cilium's runtime `fq`, and `10-coredump-debian.conf` resets `kernel.core_pattern`. The
existing `eth0` qdisc keeps `fq`, and Cilium's sysctl reconciler puts `fq` back on its own
(observed on the live node within minutes, no restart). The rp_filter values survive because Cilium
keeps them in `99-zzz-override_cilium.conf`.

I/O scheduler rule:

```bash
echo 'ACTION=="add|change", SUBSYSTEM=="block", ENV{DEVTYPE}=="disk", KERNEL=="sd[a-z]*", ATTR{queue/scheduler}="none"' | sudo tee /etc/udev/rules.d/60-io-scheduler.rules
```

```bash
sudo udevadm control --reload-rules && sudo udevadm trigger --subsystem-match=block --action=change
```

Disable unneeded services:

```bash
sudo systemctl disable --now iscsid.socket iscsid.service open-iscsi.service multipathd.socket multipathd.service snapd.socket snapd.service snapd.seeded.service motd-news.timer || true
```

```bash
sudo rm -f /etc/multipath.conf
```

Verify: `1`, `|/bin/false`, `1048576`, `fq` with `bbr`, `[none]`, and `inactive` for each unit.

```bash
sysctl net.ipv4.tcp_mtu_probing kernel.core_pattern vm.max_map_count net.core.default_qdisc net.ipv4.tcp_congestion_control; cat /sys/block/sd*/queue/scheduler; systemctl is-active iscsid.socket iscsid multipathd snapd.socket snapd motd-news.timer
```

If `default_qdisc` still shows `fq_codel` a few minutes after a `sysctl --system`, restart the
Cilium agent so it re-applies `fq`:

```bash
kubectl -n kube-system rollout restart ds/cilium && kubectl -n kube-system rollout status ds/cilium
```

### 3.3 NIC multiqueue (applied 2026-11-03)

`queues = var.cpu_cores` in `modules/proxmox/main.tf` gives the VM NIC one queue pair per
vCPU. Applying it hot-replugs the NIC (short outage); reboot the node afterwards so Cilium
attaches cleanly. Any `make plan` that shows the VM as `-/+` (replace) must stop: it would
rebuild the node, and `prevent_destroy` makes such a plan fail. The usual cause is
`disk.file_id` after a cloud-image re-pin, which `ignore_changes` covers.

Verify: `Combined:` equals `cpu_cores` (10 on this host), `mq` with one `fq` per queue, and
Cilium reports `EDT with BPF [BBR] [eth0]`:

```bash
ssh ubuntu@192.168.50.55 'ethtool -l eth0; tc qdisc show dev eth0 | head'
kubectl -n kube-system exec ds/cilium -- cilium-dbg status | grep -iE 'BandwidthManager|Devices'
```

If `Combined` is lower after a reboot: `ssh ubuntu@192.168.50.55 'sudo ethtool -L eth0 combined <cpu_cores>'`.
Rollback: remove the `queues` line and `make apply`.

### 3.4 Graceful node shutdown

The kubelet default (`0s`) is off, so a Proxmox shutdown lets systemd kill the pods.
k3s reads kubelet drop-ins from `/var/lib/rancher/k3s/agent/etc/kubelet.conf.d/`
([k3s docs](https://docs.k3s.io/installation/configuration)). These fields are not
command-line flags, so the REL-00 flag-override problem does not apply.

Check for unattended-upgrades' logind cap (`unattended-upgrades-logind-maxdelay.conf`
limits the delay to 30s; see the [Kubernetes docs](https://kubernetes.io/docs/concepts/cluster-administration/node-shutdown/)):

```bash
ls /usr/lib/systemd/logind.conf.d/ /etc/systemd/logind.conf.d/ 2>/dev/null
```

```bash
sudo tee /var/lib/rancher/k3s/agent/etc/kubelet.conf.d/50-graceful-shutdown.conf <<'EOF'
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
shutdownGracePeriod: 90s
shutdownGracePeriodCriticalPods: 20s
EOF
```

If the check listed the unattended-upgrades file, mask it:

```bash
sudo mkdir -p /etc/systemd/logind.conf.d && sudo ln -sf /dev/null /etc/systemd/logind.conf.d/unattended-upgrades-logind-maxdelay.conf
```

```bash
sudo systemctl restart k3s
```

Verify: a `delay` lock from the kubelet, and `t 90000000` (90 s in µs).

```bash
systemd-inhibit --list | grep -i kubelet; busctl get-property org.freedesktop.login1 /org/freedesktop/login1 org.freedesktop.login1.Manager InhibitDelayMaxUSec
```

After every reboot, check and clean up. Pods stopped by a graceful shutdown end as `Failed`
(reason `Terminated`, "Pod was terminated in response to imminent node shutdown") and their
Deployments create new ones. Expect a second group too: ~190 `cilium-operator` pods with reason
`NodeShutdown` ("Pod was rejected as the node is shutting down"). The operator tolerates every
taint (it must run while the node is NotReady at boot), so during the last ~20 s of the shutdown
(the critical-pod phase) its ReplicaSet keeps creating replacements that the kubelet rejects.
Harmless; only the pod objects remain. Verified 2026-11-03.

Failure reasons, one line per workload:

```bash
kubectl get pods -A --field-selector=status.phase=Failed -o custom-columns=NAME:.metadata.name,REASON:.status.reason,MESSAGE:.status.message --no-headers | sed -E 's/-[a-z0-9]+-[a-z0-9]{5} / /' | sort | uniq -c | sort -rn | head
```

Postgres shut down cleanly if the running pod's log has `ready to accept connections` and no
`automatic recovery`/`not properly shut down`. Select the Running pod explicitly:
`deploy/postgres-db` may pick the old, stopped pod.

```bash
kubectl -n taskflow logs $(kubectl -n taskflow get pods -l app=postgres-db --field-selector=status.phase=Running -o name) | grep -iE 'recovery|not properly|ready to accept'
```

Then remove the old pod objects:

```bash
kubectl delete pods -A --field-selector=status.phase=Failed
```

Pods whose containers exit 0 on SIGTERM (most Go controllers, e.g. Flux) end as `Succeeded`
(`Completed`) instead. Remove those owned by a ReplicaSet; finished Job pods keep their logs:

```bash
kubectl get pods -A --field-selector=status.phase=Succeeded -o jsonpath='{range .items[?(@.metadata.ownerReferences[0].kind=="ReplicaSet")]}{.metadata.namespace}{" "}{.metadata.name}{"\n"}{end}' | while read ns n; do kubectl -n "$ns" delete pod "$n"; done
```

Rollback: delete the drop-in, remove the `/dev/null` symlink, restart k3s.

### 3.5 Root disk: image cleanup (k3s restart for the GC settings)

On 2026-11-03 the root disk was 79 % full: `/var/lib/rancher/k3s/agent/containerd` held
68 GB in 269 images. Data volumes (Postgres, VictoriaMetrics, Loki, Alloy) are separate
Proxmox CSI disks and do not count here.

```bash
sudo du -xh --max-depth=4 /var/lib /var/log 2>/dev/null | sort -rh | head -20
```

One-off cleanup of images no container uses (Jobs/CronJobs re-pull on their next run).
`crictl`'s default 2 s timeout is too short for hundreds of images (`DeadlineExceeded`);
containerd then frees the layers asynchronously, so `df` drops a minute or so later:

```bash
sudo k3s crictl --timeout=2m rmi --prune; sudo k3s crictl images -q | wc -l
```

```bash
df -h /; sudo sh -c 'du -sh /var/lib/rancher/k3s/agent/containerd/*'
```

Result on 2026-11-03: 269 → 73 images, root disk 78 % → 23 % (75 → 22 GB).

Keep it from growing back (the restart is what loads the drop-in):

```bash
sudo tee /var/lib/rancher/k3s/agent/etc/kubelet.conf.d/50-image-gc.conf <<'EOF'
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
imageMaximumGCAge: 168h
imageGCHighThresholdPercent: 75
imageGCLowThresholdPercent: 65
EOF
```

```bash
sudo systemctl restart k3s
```

Confirm the kubelet loaded both drop-ins (§3.4 and this one):

```bash
sudo k3s kubectl get --raw "/api/v1/nodes/$(sudo k3s kubectl get nodes -o jsonpath='{.items[0].metadata.name}')/proxy/configz" | jq '.kubeletconfig | {shutdownGracePeriod, shutdownGracePeriodCriticalPods, imageMaximumGCAge, imageGCHighThresholdPercent, imageGCLowThresholdPercent}'
```

The other large root-disk user is the policy-reporter Trivy plugin's emptyDir (~1.6 GB): its
local copy of the vulnerability database, re-downloaded on restart and not growing with images.

Leftovers worth removing once confirmed unused:

- `/var/lib/longhorn` (Longhorn replica data, 277 MB; removed 2026-11-03). Confirm no PV
  still references it first. On the node the kubeconfig is root-only, so use `sudo k3s kubectl`:
  `sudo k3s kubectl get pv -o wide | grep -i longhorn` must print nothing.
- Old k3s binary directories in `/var/lib/rancher/k3s/data` (~250 MB each, one per k3s
  upgrade). Keep the ones `current` and `previous` point to, and any a running process
  still uses: container shims started under an older k3s keep running from its directory
  (k3s restarts with `KillMode=process`), and deleting it breaks exec/stop for those pods.

```bash
sudo ls -la /var/lib/rancher/k3s/data/; sudo ls -l /proc/[0-9]*/exe 2>/dev/null | grep -oE 'k3s/data/[0-9a-f]{12}' | sort | uniq -c
```

### 3.6 Further node checks

```bash
findmnt -no OPTIONS /; cat /sys/kernel/mm/transparent_hugepage/enabled; ls -lh /var/lib/rancher/k3s/server/db/; df -h /; dpkg -l needrestart unattended-upgrades 2>/dev/null | grep ^ii
```

| Finding | Meaning |
|---|---|
| `discard` in the root mount options | Online TRIM on every delete; with container churn on thin LVM the weekly `fstrim.timer` alone is usually cheaper. Measure before changing |
| THP `[always]` | Hurts Redis/Postgres latency; set `madvise`. `[madvise]` (Ubuntu default) is fine |
| `state.db` hundreds of MB | kine only VACUUMs when k3s starts; a restart reclaims the space. Tens of MB is fine |
| needrestart / unattended-upgrades installed | Services restart and kernels install on their own schedule; belongs with REL-08 (planned reboots) |

Optional, same drop-in: `serializeImagePulls: false` and `maxParallelImagePulls: 3` for faster
recovery when many images must be pulled.

### 3.7 Memory and inode eviction, helm controller, API audit log, `disabled-metrics`, `fs.file-max` (one k3s restart)

The eviction drop-in, helm controller setting, audit policy and metric exclusions are in
`modules/proxmox/templates/cloud-init.yaml.tftpl` for new nodes. Audit logging and the metric
exclusions were verified on 2026-12-18; the live node also has the eviction drop-in and the
helm controller disabled. The live node still has the legacy `fs.file-max` override; removing
it is a separate, optional cleanup. Use the template as the source for the settings below.
Allow for workload disruption if a K3s restart is needed on this single-node cluster.

`disabled-metrics` (OBS-02) turns off nine apiserver histograms that nothing reads. k3s
serves a single metrics registry on both the apiserver (`:6443/metrics`) and the kubelet
(`:10250/metrics`), and its size grows with uptime, because every new resource/verb pair
adds histogram series. On 2026-11-19 it passed vmagent's 16 MiB limit, and both scrapes
failed until the 2026-11-24 reboot. `max_scrape_size: 48MiB` in
`gitops/monitoring/platform/release.yaml` stopped the failures. This flag shrinks the
body itself, from 11.7 to about 5.5 MB just after boot.

**Before.** What the kubelet uses today, whether anything still uses the helm controller,
and how much room the scheduler has:

```bash
N=$(sudo k3s kubectl get nodes -o jsonpath='{.items[0].metadata.name}')
sudo k3s kubectl get --raw "/api/v1/nodes/$N/proxy/configz" | jq '.kubeletconfig | {evictionHard, evictionSoft, evictionSoftGracePeriod}'
df -i /   # inode use: the new threshold fires below 5 % free (IFree/Inodes)
sudo k3s kubectl get helmcharts.helm.cattle.io,helmchartconfigs.helm.cattle.io -A
sudo k3s kubectl describe node "$N" | grep -A8 'Allocated resources'
sysctl fs.file-max
sudo k3s kubectl get --raw /metrics | wc -c   # metrics body size in bytes
sudo k3s kubectl get --raw /metrics | grep -c '^etcd_request_duration_seconds_bucket'
```

Before these settings are applied, expect `evictionHard` to have only
`imagefs.available` and `nodefs.available` at 5 % (the k3s
default, with **no** memory and **no** inode threshold); `df -i /` `IUse%` well below 95 %
(otherwise the restart starts with DiskPressure: prune images first, `sudo k3s crictl rmi --prune`);
no HelmChart objects; `fs.file-max = 2097152`; a metrics body of 11–17 MB depending on uptime
and some thousands of `etcd_request_duration_seconds_bucket` lines.
The 200 Mi hard threshold lowers allocatable memory by 200 Mi. Leave room for a backend
surge pod at the memory request in `gitops/apps/taskflow/backend.yaml`.

**Apply.**

```bash
# 1. kubelet drop-in: content of 50-eviction.conf from modules/proxmox/templates/cloud-init.yaml.tftpl
sudo tee /var/lib/rancher/k3s/agent/etc/kubelet.conf.d/50-eviction.conf <<'EOF'
apiVersion: kubelet.config.k8s.io/v1beta1
kind: KubeletConfiguration
evictionHard:
  memory.available: 200Mi
  nodefs.inodesFree: 5%
  imagefs.inodesFree: 5%
evictionSoft:
  memory.available: 600Mi
evictionSoftGracePeriod:
  memory.available: 1m30s
evictionMaxPodGracePeriod: 60
EOF

# 2. audit policy: content of audit-policy.yaml from modules/proxmox/templates/cloud-init.yaml.tftpl
sudoedit /etc/rancher/k3s/audit-policy.yaml && sudo chmod 600 /etc/rancher/k3s/audit-policy.yaml
sudo python3 -c 'import yaml,sys; p=yaml.safe_load(open(sys.argv[1])); assert p["kind"]=="Policy" and p["rules"]; print(len(p["rules"]), "rules")' /etc/rancher/k3s/audit-policy.yaml

# 3. Set `disable-helm-controller: true` and merge the audit arguments and
#    `disabled-metrics` from the cloud-init template into one `kube-apiserver-arg:` list.
#    Preserve unrelated arguments and never add a second YAML key.
backup="/etc/rancher/k3s/config.yaml.bak.$(date -u +%Y%m%d-%H%M%SZ)"
sudo cp -p /etc/rancher/k3s/config.yaml "$backup"
sudoedit /etc/rancher/k3s/config.yaml
sudo python3 - /etc/rancher/k3s/config.yaml <<'PY'
import sys
from pathlib import Path
import yaml

text = Path(sys.argv[1]).read_text()
keys = [key.value for key, _ in yaml.compose(text).value]
if len(keys) != len(set(keys)):
    raise SystemExit("Duplicate top-level K3s config keys")

args = yaml.safe_load(text)["kube-apiserver-arg"]
if not isinstance(args, list) or not all(isinstance(arg, str) for arg in args):
    raise SystemExit("kube-apiserver-arg must be a list of strings")
names = [arg.split("=", 1)[0] for arg in args]
if len(names) != len(set(names)):
    raise SystemExit("Duplicate kube-apiserver-arg entries")
PY
```

Continue only if both Python checks passed.

```bash
# 4. Optional: remove the legacy cap and set the running value to the 64-bit maximum.
sudo sed -i '/^fs.file-max/d' /etc/sysctl.d/99-kubernetes.conf && sudo sysctl -w fs.file-max=9223372036854775807

# 5. restart, with a second SSH session open
sudo systemctl restart k3s && sudo journalctl -u k3s -f
```

`python3` with PyYAML is part of the Ubuntu cloud image (cloud-init needs it). Run both
checks successfully before restarting; the API server validates the policy and flags at
startup. If k3s does not come back within two minutes, check the journal and restore
the previous `config.yaml` from `$backup` or undo the kubelet drop-in as appropriate,
then restart again. Keep the existing metric exclusions when rolling back audit changes.

**Verify.**

```bash
sudo k3s kubectl get --raw "/api/v1/nodes/$N/proxy/configz" | jq '.kubeletconfig | {evictionHard, evictionSoft, evictionSoftGracePeriod, evictionMaxPodGracePeriod}'
sudo ls -lh /var/lib/rancher/k3s/server/logs/
sudo tail -n 200 /var/lib/rancher/k3s/server/logs/audit.log | jq -r '[.level, .user.username, .verb, .objectRef.resource] | @tsv' | sort | uniq -c | sort -rn | head
sudo journalctl -u k3s --since -5min | grep -c 'HelmChart'
sysctl fs.file-max
sudo k3s kubectl get --raw /metrics | wc -c
sudo k3s kubectl get --raw /metrics | grep -cE '^(etcd_request_duration_seconds|apiserver_watch_events_dispatch_duration_seconds|apiserver_watch_list_duration_seconds|apiserver_storage_list_duration_seconds|apiserver_request_body_size_bytes|apiserver_response_sizes|apiserver_watch_cache_read_wait_seconds|apiserver_watch_cache_initialization_duration_seconds|apiserver_watch_events_sizes)_'
sudo k3s kubectl get --raw /metrics | grep -c '^apiserver_request_sli_duration_seconds_bucket'
```

Expected: `memory.available` 200Mi (hard) and 600Mi (soft), `nodefs.inodesFree` and
`imagefs.inodesFree` 5 % next to the two 5 % disk values (`df -i /` shows how far away the
inode threshold is);
an `audit.log` that grows; `0` for the HelmChart count (k3s no longer starts those controllers). Look at the audit
log's size after a day (`ls -lh`): the top lines of the `uniq -c` output show who writes
most, and a noisy, uninteresting writer gets a `level: None` rule in the policy (in
`modules/proxmox/templates/cloud-init.yaml.tftpl` first, then on the node).
For `disabled-metrics`: a body of about 5.5 MB, `0` lines for the nine disabled families,
and the SLI histogram still present (non-zero). The flag is only applied to metrics
registered after the API server reads its flags. If any of the nine families still shows
up, it was registered earlier in the shared k3s process: remove its name from the flag (in
the cloud-init template too), because the vmagent drop rule and `max_scrape_size` already cover it. In
VictoriaMetrics, `scrape_response_size_bytes{job="apiserver"}` drops by the same amount,
and `up{job=~"apiserver|kubelet"}` stays `1`.

To roll back the full procedure, undo the `50-eviction.conf` and any `fs.file-max` changes,
restore `config.yaml` from its backup, then restart k3s. The HelmChart CRDs stay installed
either way; with the controller off nothing acts on them.

### 3.8 Manual K3s patch upgrade and rollback

This procedure is for the single amd64 server with a SQLite datastore. Use a maintenance
window and keep SSH or the Proxmox console available. No VM reboot is required, but the
2026-12-22 upgrade from `v1.37.3+k3s1` to `v1.37.4+k3s1` briefly interrupted public
traffic. Cilium, CoreDNS and the CSI node plugin took time to recover, so API readiness
alone was insufficient.

1. Pick a stable patch release in the current minor from the
   [K3s releases](https://github.com/k3s-io/k3s/releases). Check the release notes,
   confirm the node and workloads are ready, and check free space under `/var/backups`.
2. From a root shell on the guest (`sudo -i`), stage the binary and save the old binary
   and token. Set `target` to the release you chose. Keep the printed backup path.

   ```bash
   set -euo pipefail
   umask 077
   target=v1.37.4+k3s1
   server=/var/lib/rancher/k3s/server
   backup=$(mktemp -d /var/backups/k3s-upgrade-XXXXXXXX)
   printf 'Backup directory: %s\n' "$backup"
   release="https://github.com/k3s-io/k3s/releases/download/${target/+/%2B}"
   cd "$backup"
   curl -fsSLo sha256sum-amd64.txt "$release/sha256sum-amd64.txt"
   curl -fsSLo k3s "$release/k3s"
   awk '$2 == "k3s" || $2 == "*k3s"' sha256sum-amd64.txt | sha256sum -c -
   chmod 700 k3s
   ./k3s --version
   cp -p /usr/local/bin/k3s k3s.old
   cp -L "$server/token" token
   test -s token
   ```

3. Check that the staged binary reports the target version. In the same root shell,
   stop K3s before copying the entire database directory, then replace the binary
   without changing the existing service unit or config. If the backup fails, the
   exit trap starts K3s with the old binary.

   ```bash
   staged=$(mktemp /usr/local/bin/k3s.new.XXXXXXXX)
   install -m 755 "$backup/k3s" "$staged"
   trap 'systemctl start k3s' EXIT
   systemctl stop k3s
   cp -a "$server/db" "$backup/db"
   test -s "$backup/db/state.db"
   cmp "$backup/db/state.db" "$server/db/state.db"
   mv "$staged" /usr/local/bin/k3s
   trap - EXIT
   systemctl start k3s
   ```

4. Verify `/readyz` and the node version with `k3s kubectl get --raw=/readyz` and
   `k3s kubectl get nodes`. Check Cilium, CoreDNS, the Proxmox CSI node plugin,
   PostgreSQL, TaskFlow and monitoring against their desired replica counts. Check
   that Flux reconciles and that the public frontend and `/api/v1/auth/csrf` return
   HTTP 200. If recovery stalls, inspect `journalctl -u k3s -b` and recent pod events.
5. Once the live upgrade is healthy, update `variables.tf`, `terraform.tfvars.example`,
   `README.md`, and the cloud-init test. Pin `install.sh` to the release's commit in
   the cloud-init template and verify its SHA-256 even if it is unchanged. Run
   `scripts/check-tool-versions.sh` and `make validate test`. The live node does not
   need an OpenTofu apply for this upgrade.

**Rollback.** If the new version cannot be recovered, stop K3s and preserve its
post-upgrade database directory. With the service stopped, restore the saved SQLite
directory, server token and old binary together, then start K3s and repeat the health
checks. Restoring the datastore discards Kubernetes API changes made after the backup;
it does not restore application PVC data.

```bash
# On the guest as root, using the backup path printed in step 2.
set -euo pipefail
: "${backup:?Set backup to the saved upgrade backup directory}"
server=/var/lib/rancher/k3s/server
test -s "$backup/db/state.db"
test -s "$backup/token"
test -x "$backup/k3s.old"
failed=$(mktemp -d "$server/failed-upgrade-XXXXXXXX")
staged=$(mktemp /usr/local/bin/k3s.old.XXXXXXXX)
install -m 755 "$backup/k3s.old" "$staged"
systemctl stop k3s
mv "$server/db" "$failed/db"
cp -a "$backup/db" "$server/db"
install -m 600 "$backup/token" "$failed/token.restore"
mv -T "$failed/token.restore" "$server/token"
mv "$staged" /usr/local/bin/k3s
systemctl start k3s
```

Keep the backup root-only: it contains the server token and cluster data. The Dec 22
upgrade backup was saved under `/var/backups/k3s-1.37.3-touBqB4D`. It's a local
rollback copy; scheduled off-host VM and PVC backups remain open (REL-02).

---

## 4. Proxmox host (root shell)

Not managed by this repository. Use the console, or tmux over SSH, for anything
that can drop the network (§4.3).

### 4.1 Checks

```bash
pveversion; cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_driver /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor; free -h; swapon --show
```

```bash
cat /sys/kernel/mm/ksm/run /sys/kernel/mm/ksm/pages_sharing; systemctl is-active ksmtuned pve-ha-lrm pve-ha-crm; pvecm status
```

```bash
lvs -o lv_name,data_percent,metadata_percent pve; zpool list 2>/dev/null; qm config 900 | grep -E '^(net0|scsi|cpu|memory|balloon)'
```

```bash
ip -br link; journalctl -k | grep -i 'hardware unit hang'
```

For each physical NIC (example `eno1`):

```bash
ethtool -S eno1 | grep -iE 'drop|miss|err' | grep -v ': 0'
```

### 4.2 Low-risk changes

**CPU governor** (skip if already `performance`):

```bash
apt update && apt install -y linux-cpupower lm-sensors
```

```bash
cat > /etc/systemd/system/cpu-performance.service <<'EOF'
[Unit]
Description=Set CPU frequency governor to performance
After=multi-user.target

[Service]
Type=oneshot
ExecStart=/usr/bin/cpupower frequency-set -g performance

[Install]
WantedBy=multi-user.target
EOF
```

```bash
systemctl daemon-reload && systemctl enable --now cpu-performance.service && cpupower frequency-info | grep -E 'governor|current CPU'
```

Watch temperatures under load with `sensors`. Undo:
`systemctl disable --now cpu-performance.service && cpupower frequency-set -g powersave`.

**Microcode.** Confirm `non-free-firmware` is enabled (if nothing prints, add it to the
Debian repository lines), then install `intel-microcode` or `amd64-microcode`. It loads
at the next reboot.

```bash
grep -rn non-free-firmware /etc/apt/sources.list /etc/apt/sources.list.d/
```

```bash
apt update && apt install -y intel-microcode
```

**KSM off** — only with comfortable RAM headroom (available > ~25 % in `free -h`):

```bash
systemctl disable --now ksmtuned && echo 2 > /sys/kernel/mm/ksm/run
```

**HA services off** — only if `pvecm status` reports no cluster configuration
(corosync already does not start on a standalone node). Undo:
`systemctl enable --now pve-ha-crm pve-ha-lrm`.

```bash
systemctl disable --now pve-ha-lrm pve-ha-crm
```

**SSD trim and thin-pool health** (thin pools over-provision; watch Data%/Meta%):

`lvs` Data% on a Proxmox CSI volume counts every block written since the last trim, so it can
far exceed real use: on 2026-11-03 the Trivy server cache (`data-trivy-server-0`, 5 Gi) showed
93 % in `lvs` but 33 % inside the pod, because each DB update rewrites ~1 GB and the node's
`fstrim.timer` runs weekly. Check real use inside the pod (`df`) before resizing anything;
`sudo fstrim -av` on the node returns the blocks at once (2026-11-03: Trivy volume 92.75 % → 35 %,
thin pool 10.66 % → 9.50 %).

A trim only reaches the thin pool if the Proxmox disk has `discard=on`. One CSI volume (`scsi2`,
`vm-9999-pvc-4299…`, 8 Gi) was attached without it by an older plugin version and stayed at
61.62 % after the trim. Add it with the full existing line (keep the `wwn`, which the CSI driver
uses to find the disk); Proxmox applies it at the next VM reboot:

```bash
qm set 900 --scsi2 local-lvm:vm-9999-pvc-4299b1b3-248e-416e-ab15-28d71c74098a,backup=0,cache=writethrough,discard=on,iothread=1,replicate=0,size=8G,ssd=1,wwn=0x5056432d49443032
```

Applied at the 2026-11-03 reboot: after `fstrim -av` the volume went from 61.62 % to 24.21 % and
the thin pool to 8.72 %. Check with `qm pending 900` that no `new` lines remain.

```bash
systemctl enable --now fstrim.timer && lvs -o lv_name,data_percent,metadata_percent pve
```

**Swappiness** — only if `swapon --show` lists swap:

```bash
echo 'vm.swappiness = 10' > /etc/sysctl.d/90-swappiness.conf && sysctl -p /etc/sysctl.d/90-swappiness.conf
```

### 4.3 Conditional changes

**ZFS ARC cap** — only if `zpool list` shows pools (4 GiB shown; adjust):

```bash
echo 'options zfs zfs_arc_max=4294967296' > /etc/modprobe.d/zfs.conf && echo 4294967296 > /sys/module/zfs/parameters/zfs_arc_max && update-initramfs -u -k all
```

**Ring buffers** — only if `ethtool -S` showed drops. Read the maximums, then set them:

```bash
ethtool -g eno1
```

```bash
ethtool -G eno1 rx 4096 tx 4096
```

Persist with `post-up /usr/sbin/ethtool -G eno1 rx 4096 tx 4096` under `iface eno1`
in `/etc/network/interfaces`.

**TSO/GSO off** — only if the kernel log showed "Hardware Unit Hang":

```bash
ethtool -K eno1 tso off gso off
```

Persist with `post-up /usr/sbin/ethtool -K eno1 tso off gso off` in the same stanza.

### 4.4 Proxmox VE 9

The host runs PVE 9.2 (kernel 7.0, checked 2026-11-03); PVE 8 is end of life. The 8 → 9
upgrade procedure was removed once the upgrade was done (see `git log`).

### 4.5 Host housekeeping and SSD wear (2026-11-03)

Applied on the host:

- `rpcbind` stopped and masked (only needed for NFS storage; listened on `0.0.0.0:111`).
  Undo: `systemctl unmask rpcbind.service rpcbind.socket && systemctl enable --now rpcbind.socket`.
- Unused Wi-Fi driver blacklisted in `/etc/modprobe.d/blacklist-wifi.conf` (`rtw89_8852be`,
  `rtw89_8852b`, `rtw89_8852b_common`) and unloaded.

Open on the host (see the status list at the top of this document):

- **SMART self-tests.** smartd runs but schedules none. Short test daily at 02:00, long test on
  Saturdays at 03:00 (check the `DEVICESCAN` line first; this assumes the Debian default):

  ```bash
  grep -n '^DEVICESCAN' /etc/smartd.conf
  ```

  ```bash
  sed -i.bak 's#^DEVICESCAN -d removable -n standby #DEVICESCAN -d removable -n standby -s (S/../.././02|L/../../6/03) #' /etc/smartd.conf && systemctl restart smartd && journalctl -u smartd -n 8 --no-pager
  ```

- **Notification target.** smartd mails root only; Proxmox forwards it once a target exists:
  set root@pam's email (Datacenter → Permissions → Users), add an SMTP/Gotify/Webhook target
  (Datacenter → Notifications), attach it to `default-matcher`, press Test.
- **SSH key-only.** `PermitRootLogin prohibit-password`, `PasswordAuthentication no`,
  `KbdInteractiveAuthentication no` in `/etc/ssh/sshd_config.d/10-hardening.conf` (Debian reads
  it before the main file; sshd keeps the first value). Test
  `ssh -o PasswordAuthentication=no -o PreferredAuthentications=publickey root@<host> true` first;
  the OpenTofu provider logs in as root with the SSH agent key, so key-only is compatible.
- **Web UI 2FA** (TOTP, Datacenter → Permissions → Two Factor).
- **`lm-sensors`**: check CPU temperature (`k10temp`) under load now that the governor and EPP
  are on `performance`.
- **Backups (REL-02)** to a target off this SSD. CSI volumes are attached with `backup=0`, so a
  VM backup holds only the root disk; the target (USB disk, NAS, Proxmox Backup Server, S3)
  decides the setup.

**SSD wear.** The only disk is a 512 GB OEM NVMe (`WPBSNM8-512GMP`): 10 % used after 10.8 TB written in
1,050 power-on hours (~250 GB/day on average), which puts the vendor's 100 % mark (~108 TB) about
13 months out. After the memory and image fixes a 10-minute sample showed ~99 GB/day (~2.7 years).
Measure per volume on the host (exclude `pve-data-tpool`/`pve-data_tdata`, the pool totals):

```bash
s(){ for d in /sys/block/dm-*; do echo "$(cat $d/dm/name) $(awk '{print $7}' $d/stat)"; done; }; s >/tmp/w1; sleep 300; s >/tmp/w2; join <(sort /tmp/w1) <(sort /tmp/w2) | awk '{printf "%8.1f GB/day  %s\n", ($3-$2)*512*288/1e9, $1}' | sort -rn | head -15
```

Per-volume result (5-minute sample, 2026-11-03): VM root disk 94.9 GB/day, VictoriaMetrics PVC
11.6, thin-pool metadata (`pve-data_tmeta`) 11.6, Alloy PVC 2.6, everything else ≤ 1.1; host swap
0. Changes from it:

- VictoriaMetrics: `inmemoryDataFlushInterval: "1m"` (default 5s) in
  `gitops/monitoring/platform/release.yaml`. The VictoriaMetrics docs recommend bigger intervals
  for flash storage with limited write cycles; unflushed data stays queryable, an unclean shutdown
  loses up to 1m. Re-measure the `4299b1b3` volume a day after Flux applies it.
- VM root disk, per-process sample in the guest (2026-11-03): `k3s-server` 59.5 GB/day (kine/SQLite),
  `kustomize-controller` 16.6, VictoriaMetrics 7.1, journald 1.8, everything else < 1.
- Flux: `kustomize-controller` and `helm-controller` build in memory (`temp` emptyDir with
  `medium: Memory`, a `spec.kustomize.patches` entry in
  `gitops/infrastructure/flux-instance/flux-instance.yaml`). The artifact is ~3.3 MB unpacked, so
  16.6 GB/day means ~5,000 builds a day: check for a Kustomization stuck retrying.
- k3s SQLite (kine), 5-minute breakdown 2026-11-03: ~7.7 writes/s, 73 % of them Lease renewals
  (~2.2 MiB of object data per 5 min). Each write rewrites several 4 KiB pages (table + six
  indexes) in the WAL and again at checkpoint, so the write count, not the object size, drives
  the ~59 GB/day. Lease holders: Kyverno x4, VictoriaMetrics operator and cilium-operator every
  2s; Flux x6, Flux Operator, Proxmox CSI x3 and the Cilium L2 lease every 5s. k3s's own
  controller manager and scheduler hold no Lease on this single server.
- Leases now renewed every 15s (lease 60s, renew 40s unless noted), one commit per component:

  | Component | Where | Setting |
  |---|---|---|
  | Kyverno (admission, reports; the background and cleanup controllers have since been disabled) | `kyverno/release.yaml`, per-controller `extraArgs` (`admissionController.container.extraArgs`) | `leaderElectionRetryPeriod: 15s` (Kyverno derives lease 6x = 90s, renew 5x = 75s) |
  | cilium-operator | `cilium/release.yaml`, `operator.extraArgs` | `--leader-election-*` |
  | VictoriaMetrics operator | `monitoring/platform/release.yaml` | `leader-elect: "false"` + `strategy: Recreate` (no retry-period flag exists) |
  | Flux x6 | FluxInstance kustomize patch (args appended to every controller Deployment) | `--leader-election-*` |
  | Flux Operator | `flux-operator/release.yaml`, `extraArgs` | `--leader-election-*` |
  | Proxmox CSI attacher/provisioner/resizer | `proxmox-csi/release.yaml`, `controller.<sidecar>.args` | `--leader-election-*` |
  | Cilium L2 announcement (added later the same day) | `cilium/release.yaml`, `l2announcements` | `leaseDuration: 60s`, `leaseRenewDeadline: 40s`, `leaseRetryPeriod: 15s`. Renewals follow `leaseRetryPeriod` (measured), not the renew deadline the chart's description suggests |

  Expected: ~3.9 fewer writes/s (~7.3 → ~3.4). Compare leases with the per-lease count over the
  last 3,000 IDs. kine compacts every 5 minutes and deletes superseded revisions, so part of that
  ID range is gone (on 2026-11-03 only ~1,560 of 3,000 IDs remained): use the counts for ratios
  between leases only. For absolute rates use the `id > A` sample over 5 minutes, which counts
  rows before compaction removes them:

  ```bash
  sqlite3 -readonly -column /var/lib/rancher/k3s/server/db/state.db "SELECT COUNT(*) AS writes, name FROM kine WHERE id > (SELECT MAX(id)-3000 FROM kine) AND name LIKE '/registry/leases/%' GROUP BY name ORDER BY writes DESC LIMIT 25"
  ```

- **Result, 30 min after the Flux, VictoriaMetrics and lease changes (2026-11-03):**

  | Measure | Before | After |
  |---|---|---|
  | VM root disk (host `dm-*`) | 94.9 GB/day | 17.4 GB/day |
  | Thin-pool metadata (`pve-data_tmeta`) | 11.6 | 0.6 |
  | VictoriaMetrics PVC (host) | 11.6 | 4.8 |
  | Thin pool total (`pve-data_tdata`) | 122 | 28.6 |
  | `k3s-server` (guest `write_bytes`) | 59.5 | 24.1 |
  | `kustomize-controller` (guest) | 16.6 | ~0 |

  The metadata churn came from Flux's `/tmp` file churn, not from the root mount's online
  `discard`, so the root mount stays as it is. All controller Leases (including the Cilium L2
  announcement lease) now renew every ~15s instead of 2–5s.
  At ~30 GB/day the NVMe reaches the vendor's 100 % estimate in roughly 8-9 years instead of ~13
  months; confirm with the 24 h `Data Units Written` delta. journald rose to 4.1 GB/day right
  after the restarts: check the noisiest unit before acting.

- k3s: the breakdown by object type used above:

  ```bash
  DB=/var/lib/rancher/k3s/server/db/state.db; A=$(sqlite3 -readonly $DB 'SELECT MAX(id) FROM kine'); sleep 300; sqlite3 -readonly -column $DB "SELECT COUNT(*) AS writes, SUM(LENGTH(value)+IFNULL(LENGTH(old_value),0))/1024 AS kib, substr(name,1,instr(substr(name,11),'/')+9) AS kind FROM kine WHERE id > $A GROUP BY kind ORDER BY kib DESC LIMIT 15"
  ```

and over 24 h from the drive's counter (one unit = 512,000 bytes):

```bash
smartctl -A /dev/nvme0n1 | grep 'Data Units Written'; date
```

## 5. Measuring

Change one thing at a time; compare a week of baseline with the period after.

- **Edge latency:** Envoy p95 in Grafana (`cilium-envoy` VMServiceScrape).
- **Softirq spread** (does multiqueue matter?): `mpstat -P ALL 1` on the node, or `rate(node_cpu_seconds_total{mode="softirq"}[5m])` per CPU.
- **Network:** the netperf procedure in `reports/CILIUM_REVIEW_2026-10.md` §7.1.
- **Disk:** the PromQL in `reports/PERF_DEEP_DIVE_2026-10.md` §2.4, and `fio` on a Proxmox CSI volume.
- **Governor:** repeat the above with only the governor changed.

---

## 6. Community evidence

Most of these tweaks have forum anecdotes or old tests, not controlled benchmarks on
current versions. Checked November 2026.

| Tweak | Best evidence | Strength |
|---|---|---|
| `aio` mode, IOThreads | [Blockbridge PVE 7.2 benchmark](https://kb.blockbridge.com/technote/proxmox-aio-vs-iouring/) (2022, 32 VMs, NVMe/TCP, fio): IOThreads ~15 % at QD1; `native` vs `io_uring` within noise; `aio=native` can block on thin LVM ([forum thread](https://forum.proxmox.com/goto/post?id=505168)) | The only real benchmark here; enterprise storage, older kernel |
| CPU governor | OPNsense VM on Proxmox: ~1.2 Gb/s iperf3 on `powersave`, near line rate (2.5 Gb/s) on `performance` ([forum](https://forum.opnsense.org/index.php?topic=39089.0)); ramp-up "micro lags" ([forum](https://forum.proxmox.com/goto/post?id=213063)) | Anecdotal |
| virtio-net multiqueue | [Original 2012 patch series](https://lwn.net/Articles/503332): large TCP_RR gains, bulk throughput flat (~9.3 Gbps), small-packet regressions | Old; no modern benchmark |
| KSM | PVE 1.5-era reports of `ksmd` at 30–70 % CPU ([forum](https://forum.proxmox.com/goto/post?id=21650)); `ksmtuned` threshold ~20 % free RAM ([forum](https://forum.proxmox.com/goto/post?id=392764)); side-channel warning ([Proxmox wiki](https://pve.proxmox.com/wiki/Kernel_Samepage_Merging_(KSM))) | Old |
| Guest I/O scheduler | [Red Hat](https://access.redhat.com/solutions/5427): `mq-deadline` vs `none` "statistically close"; [virtio-blk patch](https://lkml.iu.edu/hypermail/linux/kernel/2312.0/09249.html): 270k vs 450k IOPS on single-queue virtio-blk | Weak for virtio-scsi |
| Cilium datapath | `reports/CILIUM_REVIEW_2026-10.md` §7 | — |

No published benchmarks exist for `tcp_mtu_probing`, the HA services or the package
cleanup; those are reliability and wear changes, not speed.
