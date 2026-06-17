#!/usr/bin/env bash
# Three-way comparison demonstrating that autoscaling needs BOTH:
#   1. The right scaling signal (KEDA on RPS, not CPU)
#   2. A way for new pods to receive traffic (L7 ingress, not raw L4 Service)
#
# Pre-req:
#   make up                         (installs everything including ingress)
#   make port-forward &             (localhost:8081 — Service direct, L4)
#   make ingress-port-forward &     (localhost:8082 — through nginx, L7)
set -euo pipefail
NS=iocheck
DUR="${DUR:-90s}"
CONC="${CONC:-100}"
PAYLOAD='{"type":"ip","value":"185.199.108.153"}'

print_section() {
  echo
  echo "================================================================="
  echo "  $1"
  echo "================================================================="
}

run_load() {
  local label="$1" url="$2"
  local out=/tmp/hey-${label}.txt

  echo ">> warming up $url"
  hey -z 5s -c 20 -m POST -T application/json -d "$PAYLOAD" "$url" >/dev/null 2>&1 || true

  echo ">> firing $CONC concurrent for $DUR against $url"
  hey -z "$DUR" -c "$CONC" -m POST -T application/json -d "$PAYLOAD" "$url" > "$out" 2>&1 &
  local hey_pid=$!

  local samples=$((${DUR%s} / 15))
  for i in $(seq 1 "$samples"); do
    sleep 15
    local n=$(kubectl -n $NS get pods -l app=iocheck-api --no-headers 2>/dev/null | grep -c Running || echo 0)
    local top=$(kubectl top pods -n $NS -l app=iocheck-api --no-headers 2>/dev/null | awk '{print $2}' | tr -d 'm' | paste -sd+ - | bc 2>/dev/null || echo "?")
    printf "   t=%02ds  pods=%d  total_cpu=%sm\n" $((i*15)) "$n" "$top"
  done
  wait $hey_pid

  echo
  echo "Per-pod CPU at end of run:"
  kubectl top pods -n $NS -l app=iocheck-api --no-headers | awk '{printf "   %-30s %s\n", $1, $2}'
  echo
  grep "Requests/sec:" "$out" | head -1
  echo "Latency:"
  awk '/Latency distribution:/,/Details/' "$out" | grep '%%' | head -7
}

# ---- Test 1: replicas pinned at 2, no HPA ----
print_section "TEST 1: HPA disabled (replicas pinned at 2)"
./scripts/freeze-replicas.sh freeze >/dev/null
sleep 3
run_load "no-hpa" "http://localhost:8081/lookup"
echo ">> cooling down 90s..."
sleep 90

# ---- Test 2: HPA enabled, hitting L4 Service ----
print_section "TEST 2: HPA enabled, traffic via L4 Service (connection pinning)"
./scripts/freeze-replicas.sh restore >/dev/null
sleep 10
run_load "hpa-l4" "http://localhost:8081/lookup"
echo ">> cooling down 90s..."
sleep 90

# ---- Test 3: HPA enabled, hitting L7 ingress ----
print_section "TEST 3: HPA enabled, traffic via L7 ingress (per-request balance)"
run_load "hpa-l7" "http://localhost:8082/lookup"

# ---- Summary ----
print_section "SUMMARY"
printf "%-25s %-15s %-12s %-12s\n" "test" "RPS" "p50" "p99"
echo "-----------------------------------------------------------------"
for label in no-hpa hpa-l4 hpa-l7; do
  rps=$(grep "Requests/sec:" /tmp/hey-${label}.txt | awk '{print $2}')
  p50=$(grep "50%%" /tmp/hey-${label}.txt | awk '{print $3, $4}')
  p99=$(grep "99%%" /tmp/hey-${label}.txt | awk '{print $3, $4}')
  printf "%-25s %-15s %-12s %-12s\n" "$label" "$rps" "$p50" "$p99"
done
echo
echo "Expected:"
echo "  no-hpa  vs  hpa-l4 : p99 unchanged — autoscaling alone doesn't help"
echo "                       (new pods sit idle, connections pinned)"
echo "  hpa-l4  vs  hpa-l7 : p99 drops — nginx round-robins per request,"
echo "                       new pods absorb load."
