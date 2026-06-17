#!/usr/bin/env bash
# Disable autoscaling and pin replicas, so you can measure baseline latency
# without HPA changing the variable mid-test. Restore with: ./freeze-replicas.sh restore
set -euo pipefail
NS=iocheck
CMD="${1:-freeze}"
PINNED="${PINNED:-2}"

case "$CMD" in
  freeze)
    echo ">> pausing autoscalers"
    kubectl -n "$NS" annotate scaledobject iocheck-api \
      autoscaling.keda.sh/paused-replicas="$PINNED" --overwrite 2>/dev/null \
      || echo "   (no KEDA ScaledObject — that's ok)"

    # KEDA-managed HPA is named keda-hpa-*. Plain HPA is named iocheck-api.
    for hpa in iocheck-api keda-hpa-iocheck-api; do
      kubectl -n "$NS" get hpa "$hpa" >/dev/null 2>&1 \
        && kubectl -n "$NS" patch hpa "$hpa" --type=merge \
            -p "{\"spec\":{\"minReplicas\":$PINNED,\"maxReplicas\":$PINNED}}" \
        || true
    done

    echo ">> scaling deployment to $PINNED"
    kubectl -n "$NS" scale deploy/iocheck-api --replicas="$PINNED"
    kubectl -n "$NS" rollout status deploy/iocheck-api --timeout=60s

    echo ">> ready. Pods now pinned at $PINNED."
    kubectl -n "$NS" get pods -l app=iocheck-api -o wide
    echo
    echo "Watch CPU during your test:   kubectl top pods -n $NS"
    echo "Watch HPA (should NOT move):  kubectl -n $NS get hpa -w"
    echo "Restore autoscaling:          $0 restore"
    ;;

  restore)
    echo ">> restoring autoscalers"
    kubectl -n "$NS" annotate scaledobject iocheck-api \
      autoscaling.keda.sh/paused-replicas- 2>/dev/null \
      || echo "   (no KEDA ScaledObject)"

    # If the only HPA you had was the original CPU one in all.yaml, reapply it.
    if [ -f deploy/all.yaml ]; then
      kubectl apply -f deploy/all.yaml >/dev/null
    fi
    if [ -f deploy/scaledobject.yaml ]; then
      kubectl apply -f deploy/scaledobject.yaml >/dev/null
    fi

    echo ">> autoscaling restored. Current state:"
    kubectl -n "$NS" get hpa,scaledobject 2>/dev/null || true
    ;;

  *)
    echo "usage: $0 [freeze|restore]"
    echo "  freeze  : pause autoscalers, pin to PINNED replicas (default 2)"
    echo "  restore : reapply manifests, autoscaling resumes"
    exit 1
    ;;
esac
