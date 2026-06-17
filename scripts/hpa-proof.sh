#!/usr/bin/env bash
# Reproducible proof that CPU and memory are wrong HPA signals for iocheck-api.
#
# Method:
#   1. Freeze replicas (eliminate autoscaling as a variable).
#   2. Step through load levels: idle, 10, 50, 100, 200 rps.
#   3. After each step, query Prometheus for per-pod CPU / MEM / RPS.
#   4. Print a table. Look for:
#        - CPU rises modestly, stays far below typical 70% HPA threshold.
#        - MEM flat across load (working set, not load-correlated).
#        - RPS scales 1:1 with offered load — the correct signal.
#
# Pre-req:
#   make up                     # cluster + Prometheus + ingress + port-forwards
#   (localhost:8082 = ingress, localhost:9090 = Prometheus)
#
# Usage:
#   ./scripts/hpa-proof.sh                # default steps
#   STEPS="10 100 500" ./scripts/hpa-proof.sh
set -euo pipefail

NS=iocheck
PROM="${PROM:-http://localhost:9090}"
INGRESS="${INGRESS:-http://localhost:8082/lookup}"
STEPS="${STEPS:-10 50 100 200}"
DUR="${DUR:-45s}"          # per step
CONC="${CONC:-50}"
SETTLE="${SETTLE:-25}"     # seconds after load starts before sampling (let rate[1m] fill)
COOLDOWN="${COOLDOWN:-30}" # seconds between steps
PINNED="${PINNED:-3}"
PAYLOAD='{"type":"ip","value":"185.199.108.153"}'

OUT=/tmp/iocheck-hpa-proof
mkdir -p "$OUT"
CSV="$OUT/results.csv"
echo "rps_target,pods,cpu_m_total,cpu_m_per_pod,mem_mib_total,mem_mib_per_pod,rps_observed_total,rps_per_pod" > "$CSV"

need() { command -v "$1" >/dev/null || { echo "missing: $1"; exit 1; }; }
need hey; need jq; need curl; need kubectl

promq() {
  # $1 = PromQL expression. Returns scalar sum of all series, or 0.
  local q="$1"
  curl -fsG --data-urlencode "query=$q" "$PROM/api/v1/query" \
    | jq -r '[.data.result[].value[1] | tonumber] | add // 0'
}

sample() {
  local label="$1"
  local pods cpu_total mem_total rps_total cpu_pp mem_pp rps_pp

  pods=$(kubectl -n "$NS" get pods -l app=iocheck-api --no-headers 2>/dev/null \
    | grep -c Running || echo 0)
  [ "$pods" -eq 0 ] && pods=1

  # CPU in millicores: rate(cpu_seconds_total) * 1000
  cpu_total=$(promq "sum(rate(container_cpu_usage_seconds_total{namespace=\"$NS\",pod=~\"iocheck-api-.*\",container!=\"\",container!=\"POD\"}[1m])) * 1000")
  # Working set in MiB
  mem_total=$(promq "sum(container_memory_working_set_bytes{namespace=\"$NS\",pod=~\"iocheck-api-.*\",container!=\"\",container!=\"POD\"}) / 1024 / 1024")
  # RPS observed — app exports iocheck_http_requests_total (see deploy/scaledobject.yaml).
  rps_total=$(promq "sum(rate(iocheck_http_requests_total{namespace=\"$NS\"}[1m]))")
  if [ "$rps_total" = "0" ]; then
    rps_total=$(promq "sum(rate(nginx_ingress_controller_requests{exported_namespace=\"$NS\"}[1m]))")
  fi

  cpu_pp=$(awk -v a="$cpu_total" -v p="$pods" 'BEGIN{printf "%.1f", a/p}')
  mem_pp=$(awk -v a="$mem_total" -v p="$pods" 'BEGIN{printf "%.1f", a/p}')
  rps_pp=$(awk -v a="$rps_total" -v p="$pods" 'BEGIN{printf "%.1f", a/p}')
  cpu_total=$(printf "%.1f" "$cpu_total")
  mem_total=$(printf "%.1f" "$mem_total")
  rps_total=$(printf "%.1f" "$rps_total")

  echo "$label,$pods,$cpu_total,$cpu_pp,$mem_total,$mem_pp,$rps_total,$rps_pp" >> "$CSV"
  printf "   pods=%d  cpu=%sm (%sm/pod)  mem=%sMiB (%s/pod)  rps=%s (%s/pod)\n" \
    "$pods" "$cpu_total" "$cpu_pp" "$mem_total" "$mem_pp" "$rps_total" "$rps_pp"
}

echo "================================================================="
echo "  HPA SIGNAL PROOF — measuring CPU vs MEM vs RPS under varying load"
echo "================================================================="
echo "Prometheus : $PROM"
echo "Target URL : $INGRESS"
echo "Steps      : $STEPS rps"
echo "Per step   : $DUR  concurrency=$CONC  settle=${SETTLE}s  cooldown=${COOLDOWN}s"
echo

# Verify Prometheus reachable before doing anything destructive.
curl -fsS "$PROM/-/ready" >/dev/null || { echo "Prometheus not reachable at $PROM"; exit 1; }

echo ">> freezing replicas at $PINNED so autoscaling doesn't move the goalposts"
PINNED="$PINNED" ./scripts/freeze-replicas.sh freeze >/dev/null

echo ">> baseline (idle, 0 rps)"
sleep "$SETTLE"
sample "0"

for rps in $STEPS; do
  echo
  # hey -q is per-worker QPS. Total target rps = q_per_worker * concurrency.
  # Cap concurrency at the target rps so q_per_worker >= 1.
  conc=$(( rps < CONC ? rps : CONC ))
  [ "$conc" -lt 1 ] && conc=1
  q_per=$(( rps / conc ))
  [ "$q_per" -lt 1 ] && q_per=1
  echo ">> step: target=${rps} rps  (hey -c ${conc} -q ${q_per} → ${rps} rps total)  duration=${DUR}"
  hey -z "$DUR" -q "$q_per" -c "$conc" -m POST -T application/json \
    -d "$PAYLOAD" "$INGRESS" > "$OUT/hey-${rps}.txt" 2>&1 &
  HEY_PID=$!
  sleep "$SETTLE"
  sample "$rps"
  wait $HEY_PID || true

  ach=$(grep "Requests/sec:" "$OUT/hey-${rps}.txt" | awk '{print $2}')
  echo "   hey achieved: ${ach} rps"
  echo ">> cooldown ${COOLDOWN}s"
  sleep "$COOLDOWN"
done

echo
echo "================================================================="
echo "  RESULTS  ($CSV)"
echo "================================================================="
column -s, -t < "$CSV"

echo
echo "Interpretation:"
echo "  - If cpu_m_per_pod stays well below your CPU request × 0.7,"
echo "    a CPU HPA on default thresholds will never scale this workload."
echo "  - If mem_mib_per_pod is flat across rps_target, memory is"
echo "    decoupled from load — memory HPA would scale on cache fill, not demand."
echo "  - rps_per_pod should track rps_target / pods linearly — that's the"
echo "    signal to scale on (KEDA Prometheus scaler, http_requests_per_second)."
echo
echo "Restore autoscaling:  ./scripts/freeze-replicas.sh restore"
