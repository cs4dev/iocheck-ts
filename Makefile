.PHONY: up up-clean down install build image kind-up kind-down kind-recreate load deploy logs port-forward seed lookup chaos clean prometheus keda rps-scale prom-port-forward metrics-server pf-start pf-stop ingress ingress-port-forward grafana grafana-port-forward loki loadtest loadtest-prom

# One-shot: clean kind cluster → working iocheck with RPS-based autoscaling + L7 ingress
up: kind-up load deploy metrics-server rps-scale ingress grafana seed pf-start
	@echo
	@echo "==> stack ready"
	@echo "    L4 (Service direct):  http://localhost:8081"
	@echo "    L7 (nginx ingress):   http://localhost:8082"
	@echo "    Prometheus:           http://localhost:9090"
	@echo "    Grafana:              http://localhost:3000  (admin/admin, dashboard 'iocheck')"
	@echo "    Watch autoscaling:    kubectl -n iocheck get hpa -w"
	@echo "    Stop port-forwards:   make pf-stop"
	@echo "    Tear down everything: make down"

pf-start: pf-stop
	@mkdir -p /tmp/iocheck-pf
	@echo ">> starting port-forwards in background..."
	@nohup kubectl -n iocheck port-forward svc/iocheck-api 8081:80 \
	  > /tmp/iocheck-pf/api.log 2>&1 & echo $$! > /tmp/iocheck-pf/api.pid
	@nohup kubectl -n ingress-nginx port-forward svc/ingress-nginx-controller 8082:80 \
	  > /tmp/iocheck-pf/ingress.log 2>&1 & echo $$! > /tmp/iocheck-pf/ingress.pid
	@nohup kubectl -n monitoring port-forward svc/prometheus-server 9090:80 \
	  > /tmp/iocheck-pf/prom.log 2>&1 & echo $$! > /tmp/iocheck-pf/prom.pid
	@nohup kubectl -n monitoring port-forward svc/grafana 3000:80 \
	  > /tmp/iocheck-pf/grafana.log 2>&1 & echo $$! > /tmp/iocheck-pf/grafana.pid
	@sleep 2
	@echo "   PIDs: api=$$(cat /tmp/iocheck-pf/api.pid) ingress=$$(cat /tmp/iocheck-pf/ingress.pid) prom=$$(cat /tmp/iocheck-pf/prom.pid) grafana=$$(cat /tmp/iocheck-pf/grafana.pid)"

pf-stop:
	@for f in /tmp/iocheck-pf/*.pid; do \
	  [ -f "$$f" ] && kill $$(cat "$$f") 2>/dev/null && echo ">> stopped $$(basename $$f .pid)" || true; \
	  rm -f "$$f"; \
	done

down: pf-stop kind-down

install:
	npm install

build:
	npm run build

image:
	docker build -t iocheck:dev .

kind-up:
	@if kind get clusters 2>/dev/null | grep -qx iocheck; then \
	  echo ">> 'iocheck' cluster exists, reusing it"; \
	else \
	  kind create cluster --config deploy/kind.yaml; \
	fi

# Nuke + recreate. Use when cluster is in a broken state.
kind-recreate:
	@kind get clusters 2>/dev/null | grep -qx iocheck && kind delete cluster --name iocheck || true
	kind create cluster --config deploy/kind.yaml

# Full clean reset: deletes cluster, recreates, deploys everything.
up-clean: kind-recreate up

kind-down:
	kind delete cluster --name iocheck

load: image
	kind load docker-image iocheck:dev --name iocheck

deploy:
	kubectl apply -f deploy/all.yaml
	kubectl -n iocheck rollout status statefulset/postgres --timeout=120s
	kubectl -n iocheck rollout status deploy/iocheck-api --timeout=120s

prometheus:
	kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
	helm repo add prometheus-community https://prometheus-community.github.io/helm-charts || true
	helm repo update
	helm upgrade --install prometheus prometheus-community/prometheus \
	  -n monitoring -f deploy/prometheus-values.yaml --wait --timeout 5m

keda:
	helm repo add kedacore https://kedacore.github.io/charts || true
	helm repo update
	helm upgrade --install keda kedacore/keda -n keda --create-namespace --wait --timeout 5m

# Switch from CPU HPA → RPS-based KEDA ScaledObject
rps-scale: prometheus keda
	kubectl -n iocheck delete hpa iocheck-api --ignore-not-found
	kubectl apply -f deploy/scaledobject.yaml
	@echo "watch: kubectl -n iocheck get hpa,scaledobject"

prom-port-forward:
	kubectl -n monitoring port-forward svc/prometheus-server 9090:80

grafana: prometheus loki
	helm repo add grafana https://grafana.github.io/helm-charts || true
	helm repo update
	kubectl apply -f deploy/grafana-dashboard.yaml
	helm upgrade --install grafana grafana/grafana \
	  -n monitoring -f deploy/grafana-values.yaml --wait --timeout 5m

# Loki (single-binary) + Alloy (log shipper). Pod stdout → Loki → Grafana.
loki:
	kubectl create namespace monitoring --dry-run=client -o yaml | kubectl apply -f -
	helm repo add grafana https://grafana.github.io/helm-charts || true
	helm repo update
	helm upgrade --install loki grafana/loki \
	  -n monitoring -f deploy/loki-values.yaml --wait --timeout 5m
	helm upgrade --install alloy grafana/alloy \
	  -n monitoring -f deploy/alloy-values.yaml --wait --timeout 5m
	kubectl apply -f deploy/loki-dashboard.yaml

grafana-port-forward:
	kubectl -n monitoring port-forward svc/grafana 3000:80

# L7 ingress so newly-scaled pods actually receive traffic from keepalive clients.
ingress:
	helm repo add ingress-nginx https://kubernetes.github.io/ingress-nginx || true
	helm repo update
	helm upgrade --install ingress-nginx ingress-nginx/ingress-nginx \
	  -n ingress-nginx --create-namespace \
	  --set controller.service.type=ClusterIP \
	  --set controller.admissionWebhooks.enabled=false \
	  --wait --timeout 5m
	kubectl apply -f deploy/ingress.yaml

ingress-port-forward:
	kubectl -n ingress-nginx port-forward svc/ingress-nginx-controller 8082:80

metrics-server:
	@if kubectl -n kube-system get deploy metrics-server >/dev/null 2>&1; then \
	  echo ">> metrics-server already installed, skipping"; \
	else \
	  kubectl apply -f https://github.com/kubernetes-sigs/metrics-server/releases/latest/download/components.yaml; \
	  kubectl -n kube-system patch deploy metrics-server --type='json' \
	    -p='[{"op":"add","path":"/spec/template/spec/containers/0/args/-","value":"--kubelet-insecure-tls"}]'; \
	  kubectl -n kube-system rollout status deploy/metrics-server --timeout=120s; \
	fi

logs:
	kubectl -n iocheck logs -l app=iocheck-api -f --tail=100

port-forward:
	kubectl -n iocheck port-forward svc/iocheck-api 8081:80

seed:
	@echo ">> starting temporary port-forward..."
	@kubectl -n iocheck port-forward svc/iocheck-api 8081:80 >/dev/null 2>&1 & \
	  PF_PID=$$!; \
	  trap "kill $$PF_PID 2>/dev/null" EXIT; \
	  for i in 1 2 3 4 5 6 7 8 9 10; do \
	    curl -sf localhost:8081/healthz >/dev/null 2>&1 && break; \
	    sleep 0.5; \
	  done; \
	  ./scripts/seed.sh

lookup:
	curl -sX POST localhost:8081/lookup -H 'content-type: application/json' \
	  -d '{"type":"ip","value":"185.199.108.153"}'
	@echo

chaos:
	./scripts/chaos.sh

# k6 load test. Default: k6's built-in web dashboard on http://localhost:5665
# Override: VUS=400 ITERS=200000 BASE=http://localhost:8082 make loadtest
VUS  ?= 200
ITERS ?= 100000
BASE ?= http://localhost:8082
loadtest:
	@command -v k6 >/dev/null || { echo "install: brew install k6"; exit 1; }
	@echo ">> k6 web dashboard: http://localhost:5665 (live during run)"
	K6_WEB_DASHBOARD=true K6_WEB_DASHBOARD_OPEN=true \
	BASE=$(BASE) VUS=$(VUS) ITERS=$(ITERS) \
	  k6 run scripts/k6/lookup.js

# Same load test, but ALSO push metrics to Prometheus → Grafana "k6 load test" dashboard.
# Use when you want client + server metrics on the same timeline.
loadtest-prom:
	@command -v k6 >/dev/null || { echo "install: brew install k6"; exit 1; }
	@kubectl apply -f deploy/k6-dashboard.yaml >/dev/null
	K6_PROMETHEUS_RW_SERVER_URL=http://localhost:9090/api/v1/write \
	K6_PROMETHEUS_RW_TREND_STATS='p(50),p(95),p(99),min,max,avg' \
	BASE=$(BASE) VUS=$(VUS) ITERS=$(ITERS) \
	  k6 run --out experimental-prometheus-rw \
	    --tag testid=$$(date +%s) scripts/k6/lookup.js

clean:
	kubectl delete -f deploy/all.yaml --ignore-not-found
