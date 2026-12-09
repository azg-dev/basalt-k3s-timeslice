#!/usr/bin/env bash
# Show which logical CPUs are P-cores and which are E-cores, as this machine (VM or host) sees them.
# On the 265KF (8P + 12E, no hyperthreading) P-cores report the higher max MHz.
lscpu -e=CPU,CORE,MAXMHZ,MINMHZ | sort -k3 -n -r
echo
echo "Expected on bare metal Linux: CPU 0-7 = P (higher MAXMHZ), CPU 8-19 = E."
echo "Inside a Proxmox VM MAXMHZ is often blank: then time a single-thread loop pinned per CPU:"
echo "  for c in \$(seq 0 \$(( \$(nproc) - 1 ))); do /usr/bin/time -f \"cpu \$c %es\" taskset -c \$c python3 -c 'sum(range(30_000_000))'; done"
echo "P-cores finish noticeably faster. Edit CPUSET in k8s/30-*.yaml and k8s/31-*.yaml to match."
