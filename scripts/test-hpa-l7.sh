#!/usr/bin/env bash
# Drive load via L7 ingress. Watch KEDA scale up, then scale back down.
# Pre-req: cluster up + ingress installed + ingress port-forward on 8082.
set -euo pipefail
NS=iocheck
URL="${URL:-http://localhost:8082/lookup}"
DUR="${DUR:-90s}"
CONC="${CONC:-100}"
PAYLOAD='{"type":"ip","value":"185.199.108.153"}'

snap() {
  local label="$1"
  local hpa rps cpu
  hpa=$(kubectl -n $NS get hpa keda-hpa-iocheck-api -o jsonpath='{.status.currentReplicas}/{.spec.maxReplicas}' 2>/dev/null || echo "?/?")
  rps=$(kubectl -n $NS get hpa keda-hpa-iocheck-api -o jsonpath='{.status.currentMetrics[0].external.current.averageValue}' 2>/dev/null || echo "?")
  cpu=$(kubectl top pods -n $NS -l app=iocheck-api --no-headers 2>/dev/null | awk '{print $2}' | tr -d 'm' | paste -sd+ - | bc 2>/dev/null || echo "?")
  printf "  %-15s replicas=%s  rps_per_pod=%s  total_cpu=%sm\n" "$label" "$hpa" "$rps" "$cpu"
}

echo "=== baseline ==="
snap "before"

echo
echo "=== driving load: hey -c $CONC -z $DUR against $URL ==="
hey -z "$DUR" -c "$CONC" -m POST -T application/json -d "$PAYLOAD" "$URL" > /tmp/hey-l7.txt 2>&1 &
HEY_PID=$!

# sample every 15s during load
for i in $(seq 1 6); do
  sleep 15
  snap "load t=$((i*15))s"
done
wait $HEY_PID

echo
echo "=== load summary ==="
grep "Requests/sec:" /tmp/hey-l7.txt
awk '/Latency distribution:/,/Details/' /tmp/hey-l7.txt | grep '%%' | head -7

echo
echo "=== watching scale-down (up to 3 min) ==="
for i in $(seq 1 12); do
  sleep 15
  snap "idle t=$((i*15))s"
  reps=$(kubectl -n $NS get hpa keda-hpa-iocheck-api -o jsonpath='{.status.currentReplicas}')
  if [ "$reps" = "2" ]; then
    echo
    echo "scaled back to min=2 after $((i*15))s of idle"
    exit 0
  fi
done

echo
echo "did not reach min=2 within 3 min — check for residual traffic"
exit 1
