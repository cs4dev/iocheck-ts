#!/usr/bin/env bash
# Quick HA drill: kill one API pod every 10s for 1 minute while sending traffic.
set -euo pipefail
NS=iocheck

echo "[1/2] sending background traffic..."
( for i in $(seq 1 600); do
    curl -sf -o /dev/null -X POST localhost:8081/lookup \
      -H 'content-type: application/json' \
      -d '{"type":"ip","value":"185.199.108.153"}' || echo "FAIL"
    sleep 0.1
  done ) &
TRAFFIC_PID=$!
trap "kill $TRAFFIC_PID 2>/dev/null || true" EXIT

echo "[2/2] killing one API pod every 10s, 6 rounds..."
for i in $(seq 1 6); do
  pod=$(kubectl -n $NS get pod -l app=iocheck-api -o jsonpath='{.items[0].metadata.name}')
  echo "round $i: deleting $pod"
  kubectl -n $NS delete pod "$pod" --grace-period=1 >/dev/null
  sleep 10
  kubectl -n $NS get pods -l app=iocheck-api --no-headers | wc -l | xargs -I{} echo "  pods alive: {}"
done

echo
echo "PDB status:"
kubectl -n $NS get pdb iocheck-api
echo
echo "expect: any 'FAIL' lines from traffic loop. With PDB minAvailable=2 + readiness probes, should be zero or near-zero."
