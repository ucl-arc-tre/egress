SHELL := /bin/bash
.PHONY: *

K3D_CLUSTER_NAME := "ucl-arc-tre-egress"
K3D_K3S_IMAGE_VERSION := rancher/k3s:v1.34.2-k3s1
DEV_KUBECONFIG_PATH := "kubeconfig.yaml"

DEV_IMAGE := "localhost/ucl-arc-tre-egress:dev"
RELEASE_IMAGE := "localhost/ucl-arc-tre-egress:release"

DEV_NODEPORT := 30001
DEV_EXTERNAL_PORT := 8443

DEV_RUSTFS_NODEPORT := 32000
DEV_RUSTFS_EXTERNAL_PORT := 8081

DEV_STORAGE_IMAGE := "localhost/storage-server:latest"
DEV_STORAGE_ROOT := "/tmp/storage"

DEV_AUTH_IMAGE := "localhost/auth-server:latest"
DEV_AUTH_NODEPORT := 32002
DEV_AUTH_EXTERNAL_PORT := 8900

DEV_RUSTFS_ACCESS_KEY := "rustfss3user"
DEV_RUSTFS_SECRET_KEY := "rustfss3user"
DEV_RQLITE_USERNAME := "dbuser"
DEV_RQLITE_PASSWORD := "dbuser"

define assert_command_exists
	if ! command -v $(1) &> /dev/null; then \
		echo -e "\033[0;31mERROR\033[0m: $(2)" && exit 1; \
	fi
endef

help: ## Show this help
	@echo
	@grep -E '^[a-zA-Z_0-9-]+:.*?## .*$$' $(MAKEFILE_LIST) \
		| awk 'BEGIN {FS = ":.*?## "}; {printf "\033[36m%s\033[0m|%s\n", $$1, $$2}' \
        | column -t -s '|'
	@echo

codegen:  ## Run code generation
	go generate ./...

test-unit:  ## Run unit tests
	go test ./internal/...
	go test ./pkg/...

test-e2e: dev-k3d dev-certmanager dev-rustfs dev-rqlite dev-storage dev-auth ## Run end-to-end tests
	docker buildx build --tag $(RELEASE_IMAGE) --target release .
	k3d image import $(RELEASE_IMAGE) -c $(K3D_CLUSTER_NAME)
	# s3 storage
	echo -e "\033[33mRunning e2e tests with s3 provider...\033[0m"
	helm upgrade --install --create-namespace -n e2e --wait -f e2e/values-s3.yaml egress ./chart

	kubectl apply -f e2e/deploy.yaml
	kubectl wait --for=condition=Ready certificate/egress-client -n e2e --timeout=60s
	kubectl get secret egress-client-tls-secret -n e2e -o go-template='{{index .data "tls.crt"}}' | base64 --decode > e2e/tls/tls.crt
	kubectl get secret egress-client-tls-secret -n e2e -o go-template='{{index .data "tls.key"}}' | base64 --decode > e2e/tls/tls.key
	kubectl get secret egress-client-tls-secret -n e2e -o go-template='{{index .data "ca.crt"}}' | base64 --decode > e2e/tls/ca.crt

	STORAGE_PROVIDER="s3" go test ./e2e/... -count=1
	# generic storage
	echo -e "\033[33mRunning e2e tests with generic storage provider...\033[0m"
	helm upgrade --install --create-namespace -n e2e --wait -f e2e/values-generic.yaml egress ./chart
	STORAGE_PROVIDER="generic" go test ./e2e/... -count=1

dev: dev-requirements dev-k3d dev-rustfs dev-rqlite dev-certmanager ## Deploy dev env
	docker buildx build --tag $(DEV_IMAGE) --target dev .
	k3d image import $(DEV_IMAGE) -c $(K3D_CLUSTER_NAME)
	$(MAKE) dev-helm

dev-destroy: ## Destroy the dev env
	k3d cluster delete $(K3D_CLUSTER_NAME)
	rm -rf $(DEV_STORAGE_ROOT)

dev-helm: ## Deploy the dev helm chart
	helm upgrade --install --create-namespace -n dev -f deploy/dev/values.yaml egress ./chart

dev-k3d: ## Build a k3d cluster for dev, if it doesn't exist already
	mkdir -p $(DEV_STORAGE_ROOT)
	if ! k3d cluster list | grep -q $(K3D_CLUSTER_NAME); then \
	  k3d cluster create $(K3D_CLUSTER_NAME) \
	    --image $(K3D_K3S_IMAGE_VERSION) \
		--api-port 6550 \
		--servers 1 \
		--agents 0 \
		--port "${DEV_EXTERNAL_PORT}:${DEV_NODEPORT}@server:0:direct" \
		--port "${DEV_RUSTFS_EXTERNAL_PORT}:${DEV_RUSTFS_NODEPORT}@server:0:direct" \
		--port "${DEV_AUTH_EXTERNAL_PORT}:${DEV_AUTH_NODEPORT}@server:0:direct" \
		--k3s-arg="--disable=traefik@server:*" \
		--k3s-arg="--disable=metrics-server@server:*" \
		--k3s-arg="--disable-cloud-controller@server:*" \
		--k3s-arg="--disable-helm-controller@server:*" \
		--k3s-arg="--etcd-disable-snapshots@server:*" \
		--volume "${PWD}:/repo@all" \
		--volume "${DEV_STORAGE_ROOT}:${DEV_STORAGE_ROOT}@all" \
		--no-lb \
		--wait; \
	fi
	k3d kubeconfig get $(K3D_CLUSTER_NAME) > $(DEV_KUBECONFIG_PATH)

dev-certmanager: ## Install cert-manager and setup a CA for issuing mTLS certs
	helm repo add jetstack https://charts.jetstack.io
	helm repo update jetstack
	helm upgrade cert-manager jetstack/cert-manager -n cert-manager --create-namespace --install \
      --version v1.20.0 \
	  --set crds.enabled=true
	kubectl wait --for=condition=Available deployment/cert-manager -n cert-manager --timeout=60s
	kubectl wait --for=condition=Available deployment/cert-manager-webhook -n cert-manager --timeout=60s
	# Bootstrap CA
	kubectl apply -f deploy/dev/cert-manager/ca.yaml

dev-rustfs: ## Install rustfs as an S3 compatible object store
	helm repo add rustfs https://charts.rustfs.com
	helm upgrade rustfs rustfs/rustfs -n rustfs --create-namespace --install \
	  --set secret.rustfs.access_key=$(DEV_RUSTFS_ACCESS_KEY) \
	  --set secret.rustfs.secret_key=$(DEV_RUSTFS_SECRET_KEY) \
	  --set mode.standalone.enabled=true \
	  --set replicaCount=1 \
	  --set gatewayApi.enabled=false \
	  --set gatewayApi.gatewayClass="" \
	  --set service.type=NodePort \
	  --set mode.distributed.enabled=false

dev-rqlite: ## Install rqlite for storing persistent state
	helm repo add rqlite https://rqlite.github.io/helm-charts
	helm upgrade rqlite rqlite/rqlite -n rqlite --create-namespace --install \
	  --set-json='config.users[0].username=$(DEV_RQLITE_USERNAME)' \
	  --set-json='config.users[0].password=$(DEV_RQLITE_PASSWORD)' \
	  --set-json='config.users[0].perms=["all"]' \
	  --set replicaCount=1 \
	  --set service.type=ClusterIP \
	  --set persistence.size=1Gi

dev-storage: ## Deploy the storage server
	docker buildx build -f tools/storage-server/Dockerfile --tag $(DEV_STORAGE_IMAGE) --target release .
	k3d image import $(DEV_STORAGE_IMAGE) -c $(K3D_CLUSTER_NAME)
	kubectl apply -f tools/storage-server/deploy.yaml

dev-auth: ## Deploy the auth server
	docker buildx build -f tools/auth-server/Dockerfile --tag $(DEV_AUTH_IMAGE) --target release .
	k3d image import $(DEV_AUTH_IMAGE) -c $(K3D_CLUSTER_NAME)
	kubectl apply -f tools/auth-server/deploy.yaml

dev-requirements:  ## Check if the dev requirements are satisfied
	$(call assert_command_exists, go, "Please install go: https://go.dev/doc/install")
	$(call assert_command_exists, k3d, "Please install k3d: https://k3d.io/stable/#installation")
	$(call assert_command_exists, helm, "Please install helm: https://helm.sh/docs/intro/install/")

.SILENT:  # all targets
