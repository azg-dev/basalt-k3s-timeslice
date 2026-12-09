#!/usr/bin/env bash
# Staged bring-up. Run stages one at a time:  ./scripts/bring-up.sh install|a|b|test
set -euo pipefail
cd "$(dirname "$0")/.."
NS=basalt
ready() { kubectl -n $NS rollout status deploy/basalt-"$1" --timeout=30m; }
gpu() { nvidia-smi --query-gpu=memory.used,memory.total,utilization.gpu --format=csv; }
case "${1:-}" in
  install)
    kubectl apply -f k8s/00-namespace.yaml -f k8s/10-nvidia-device-plugin-timeslicing.yaml
    echo "waiting for the node to advertise 2 x nvidia.com/gpu ..."
    for i in $(seq 1 60); do
      n=$(kubectl get node -o jsonpath='{.items[0].status.allocatable.nvidia\.com/gpu}' 2>/dev/null || true)
      [ "$n" = "2" ] && break; sleep 5
    done
    echo "allocatable nvidia.com/gpu = ${n:-none} (want 2)"; [ "${n:-}" = "2" ] || exit 1
    kubectl apply -f k8s/20-models-volume.yaml -f k8s/25-download-pack-job.yaml
    kubectl -n $NS create secret generic basalt-api-key --from-literal=key="$(head -c 24 /dev/urandom | base64 | tr -d '/+=')" --dry-run=client -o yaml | kubectl apply -f -
    kubectl -n $NS wait --for=condition=complete job/download-pack --timeout=60m
    kubectl apply -f k8s/30-basalt-a.yaml -f k8s/31-basalt-b.yaml   # both at replicas: 0
    ;;
  a)
    echo "== before"; gpu
    kubectl -n $NS scale deploy/basalt-a --replicas=1; ready a
    echo "== A up. READ THESE before starting B:"; gpu
    kubectl -n $NS logs deploy/basalt-a | grep -i -E 'vram|expert|reserve|RAM floor|slots|max-context|auto' | tail -30
    echo "If expert-cache is 'auto', A has taken nearly all free VRAM. Set a count in both configs"
    echo "(about half of what A printed), re-apply, and restart A (scale 0 then 1) before running stage b."
    ;;
  b)
    echo "== before"; gpu
    kubectl -n $NS scale deploy/basalt-b --replicas=1; ready b
    echo "== both up"; gpu
    kubectl -n $NS logs deploy/basalt-b | grep -i -E 'vram|expert|reserve|RAM floor|slots|refus' | tail -30
    free -g
    ;;
  test)
    key=$(kubectl -n $NS get secret basalt-api-key -o jsonpath='{.data.key}' | base64 -d)
    kubectl -n $NS port-forward svc/basalt-a 18081:8080 >/dev/null 2>&1 & echo $! > /tmp/pf-a.pid
    kubectl -n $NS port-forward svc/basalt-b 18082:8080 >/dev/null 2>&1 & echo $! > /tmp/pf-b.pid
    sleep 3
    ask() { curl -s "localhost:$1/v1/chat/completions" -H "Authorization: Bearer $key" -H 'content-type: application/json' \
      -d '{"model":"'"$2"'","max_tokens":256,"messages":[{"role":"user","content":"Write a 200 word story about a basalt column."}]}' \
      -w '\n%{time_total}s\n' -o /tmp/out-$2.json; tail -1 /tmp/out-$2.json 2>/dev/null; }
    echo "-- alone: A only"; time ask 18081 qwen4-35b-a3b-a
    echo "-- concurrent: A and B at once (expect each to run slower than alone)"
    ( time ask 18081 qwen4-35b-a3b-a ) & ( time ask 18082 qwen4-35b-a3b-b ) & wait
    gpu
    kill $(cat /tmp/pf-*.pid) 2>/dev/null || true
    ;;
  *) echo "usage: $0 install|a|b|test"; exit 2;;
esac
