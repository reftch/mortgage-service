.SILENT:

# Development helper for the mortgage service (Go backend + Preact/Vite frontend).
# Run `make dev` to start the backend (:8082) and the Vite dev server (:5173)
# together; Ctrl-C tears both down.

BACKEND_PORT ?= 8082
BINARY := api/mortgage-service

# Docker Compose file for the containerised stack.
COMPOSE := docker compose -f deploy/docker/compose.yml

.PHONY: build dev dev-backend dev-frontend web-install web-build api-build api-test clean \
        docker-build docker-up docker-down docker-logs docker-restart test \
        check-env k8s-build k8s-import deploy undeploy k8s-status k8s-logs

# Frontend deps (once, or after package.json changes).
web-install:
	cd web && bun install

# Production frontend build -> api/assets/ui (served by Go from /assets).
web-build: web-install
	cd web && bun run build

# Backend only: Go service on $(BACKEND_PORT).
dev-backend:
	cd api && PORT=$(BACKEND_PORT) go run .

# Frontend only: Vite dev server on :5173 (no backend API calls in this app).
# Installs deps first if node_modules is missing.
dev-frontend:
	@if [ ! -d web/node_modules ]; then (cd web && bun install); fi
	cd web && bun run dev

# Both together: backend in the background, Vite in the foreground, cleaned up on exit.
# Installs frontend deps first if node_modules is missing.
dev:
	@trap 'kill 0' EXIT; \
	(cd api && PORT=$(BACKEND_PORT) go run .) & \
	(cd web && { [ -d node_modules ] || bun install; } && bun run dev) & \
	wait

# Build a stripped, statically linked backend binary into $(BINARY).
api-build:
	cd api && CGO_ENABLED=0 go build -trimpath -buildvcs=false -ldflags="-s -w -buildid=" -o mortgage-service .
	# upx --best mortgage-service

# Run the backend test suite.
api-test:
	cd api && go test ./...

# Build both local artifacts: the Go binary and the frontend assets.
build: api-build web-build

# Verbose test run.
test:
	cd api && go test -v ./...

# --- Containerised stack (Docker Compose) ---

# Build the dashboard image.
docker-build:
	$(COMPOSE) build

# Start the service (detached).
docker-up:
	$(COMPOSE) up -d --build

# Stop and remove the containers.
docker-down:
	$(COMPOSE) down

# Follow the container logs.
docker-logs:
	$(COMPOSE) logs -f

# Rebuild and restart the stack.
docker-restart: docker-down docker-build docker-up

# --- Kubernetes (k3s on a remote host, deployed over SSH) ---

# Remote host settings (host, Docker context, image tag) come from .env;
# copy .env.example to .env to get started.
-include .env
export

K8S_APP := mortgage
K8S_MANIFEST := deploy/k8s/app.yaml

check-env:
	@test -n "$(K8S_HOST)" && test -n "$(DOCKER_CONTEXT)" && test -n "$(IMAGE)" || { echo "Set K8S_HOST, DOCKER_CONTEXT and IMAGE in .env (see .env.example)"; exit 1; }

# Build the image on the remote host (matches its architecture).
k8s-build: check-env
	docker --context $(DOCKER_CONTEXT) build -f deploy/docker/Dockerfile -t $(IMAGE) .

# Copy the image into k3s's containerd store (needs sudo on the remote host).
k8s-import: check-env
	docker --context $(DOCKER_CONTEXT) save $(IMAGE) | ssh $(K8S_HOST) 'cat > /tmp/$(K8S_APP).tar'
	ssh -t $(K8S_HOST) 'sudo k3s ctr -n k8s.io images import /tmp/$(K8S_APP).tar && rm -f /tmp/$(K8S_APP).tar'

# Build, import and apply the Kubernetes manifests.
deploy: k8s-build k8s-import
	sed 's|^\( *image:\).*|\1 $(IMAGE)|' $(K8S_MANIFEST) | ssh $(K8S_HOST) 'k3s kubectl apply -f -'

# Remove the Kubernetes resources of this service.
undeploy: check-env
	cat $(K8S_MANIFEST) | ssh $(K8S_HOST) 'k3s kubectl delete --ignore-not-found -f -'

# Show the pods, service and ingress of this service.
k8s-status: check-env
	ssh $(K8S_HOST) 'k3s kubectl -n apps get deploy,svc,ingress -l app=$(K8S_APP)'

# Follow the logs of this service.
k8s-logs: check-env
	ssh $(K8S_HOST) 'k3s kubectl -n apps logs -f deploy/$(K8S_APP)'

# --- Housekeeping ---

# Remove build artifacts (Go binary, generated frontend bundle, deps).
clean:
	rm -f $(BINARY)
	rm -rf api/assets/ui
	rm -rf web/node_modules web/dist
