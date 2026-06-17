#!/usr/bin/env bash
# Pin replicas at 2 (HPA disabled), drive load via L7 ingress, capture baseline numbers.
# Pre-req: cluster up + ingress port-forward on 8082.
set -euo pipefail
NS=iocheck
URL="${URL:-http://localhost:8082/lookup}"
DUR="${DUR:-90s}"
CONC="${CONC:-100}"
PAYLOAD='{"type":"ip","value":"185.199.108.153"}'

snap() {
  local label="$1"
  local pods cpu
  pods=$(kubectl -n $NS get pods -l app=iocheck-api --no-headers 2>/dev/null | grep -c Running || echo 0)
  cpu=$(kubectl top pods -n $NS -l app=iocheck-api --no-headers 2>/dev/null | awk '{print $2}' | tr -d 'm' | paste -sd+ - | bc 2>/dev/null || echo "?")
  printf "  %-15s pods=%s  total_cpu=%sm\n" "$label" "$pods" "$cpu"
}

echo "=== freezing replicas at 2 ==="
./scripts/freeze-replicas.sh freeze >/dev/null
sleep 3
snap "frozen"

echo
echo "=== driving load: hey -c $CONC -z $DUR against $URL ==="
hey -z "$DUR" -c "$CONC" -m POST -T application/json -d "$PAYLOAD" "$URL" > /tmp/hey-no-hpa.txt 2>&1 &
HEY_PID=$!

for i in $(seq 1 6); do
  sleep 15
  snap "load t=$((i*15))s"
done
wait $HEY_PID

echo
echo "=== per-pod CPU at end ==="
kubectl top pods -n $NS -l app=iocheck-api --no-headers | awk '{printf "   %-30s %s\n", $1, $2}'

echo
echo "=== summary ==="
grep "Requests/sec:" /tmp/hey-no-hpa.txt
awk '/Latency distribution:/,/Details/' /tmp/hey-no-hpa.txt | grep '%%' | head -7

echo
echo ">> restore autoscaling: ./scripts/freeze-replicas.sh restore"
