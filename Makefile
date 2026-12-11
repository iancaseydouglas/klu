SHELL := /usr/bin/env bash
.DEFAULT_GOAL := help
export PATH := $(CURDIR)/.bin:$(PATH)

B := bash bootstrap
T := bash tests/static

.PHONY: help preflight tools-static tools-runtime host-sysctl host-routes network registry frr mgmt capi flux push \
	vars-sync seed unseal-transit vault vault-onboard control phase1 phase2 phase3 phase4 phase5 up down-clusters down recover \
	verify verify-phase1 verify-phase2 verify-phase3 verify-phase4 verify-phase5 static lint render schemas test \
	secrets-scan doctor diagnose resources purge-secrets

help: ## list targets
	@awk -F ':.*## ' '/^[a-z0-9-]+:.*## / {printf "%-16s %s\n", $$1, $$2}' $(MAKEFILE_LIST)

preflight: ## read-only host checks
	$(B)/preflight.sh

tools-static: ## install the pinned static toolchain into .bin/
	$(B)/tools.sh static

tools-runtime: ## install kubectl, kind, clusterctl and the cilium CLI into .bin/
	$(B)/tools.sh runtime

host-sysctl: ## print the sysctl commands; apply them only with SUDO_OK=1
	@printf '%s\n' 'fs.inotify.max_user_instances = 2048' 'fs.inotify.max_user_watches = 1048576' 'net.ipv4.ip_forward = 1' >.host-sysctl.tmp
	@echo 'sudo install -m 0644 .host-sysctl.tmp /etc/sysctl.d/99-klu.conf && sudo sysctl --system'
	@if [[ "$(SUDO_OK)" == 1 ]]; then sudo install -m 0644 .host-sysctl.tmp /etc/sysctl.d/99-klu.conf && sudo sysctl --system >/dev/null && echo applied; \
	else echo 'not applied: re-run with SUDO_OK=1'; fi
	@rm -f .host-sysctl.tmp

host-routes: ## add the host route to the LoadBalancer range (sudo, asks first)
	$(B)/host-routes.sh apply

network: ## docker network
	$(B)/network.sh

registry: ## Zot registry
	$(B)/registry.sh

frr: ## FRR router
	$(B)/frr.sh

mgmt: ## kind management cluster
	$(B)/mgmt.sh

capi: ## Cluster API providers
	$(B)/capi.sh

flux: ## Flux controllers and the root objects
	$(B)/flux.sh

push: ## push charts and the fleet artifact to the registry
	$(B)/push.sh

vars-sync: ## write klu-vars ConfigMaps and fetch kubeconfigs
	$(B)/vars-sync.sh

seed: ## generate CAs and listener certificates, seed their Secrets
	$(B)/seed.sh

unseal-transit: ## unseal the Transit Vault after a restart
	$(B)/transit-vault.sh

vault: ## bootstrap the HA Vault (init, PKI, policies)
	$(B)/vault-bootstrap.sh

vault-onboard: ## per-cluster Kubernetes auth, CLUSTER=<name>
	@[[ -n "$(CLUSTER)" ]] || { echo 'usage: make vault-onboard CLUSTER=<name>'; exit 2; }
	$(B)/vault-onboard.sh $(CLUSTER)

control: ## the control cluster only: registry, management cluster, Cluster API, Flux
	$(B)/up.sh --control-only

phase1: ## + FRR, workload-01 with Cilium and BGP peering
	$(B)/up.sh --phase 1

phase2: ## + the other enabled clusters, ClusterMesh
	$(B)/up.sh --phase 2

phase3: ## + Transit Vault, HA Vault, PKI, per-cluster auth
	$(B)/up.sh --phase 3

phase4: ## + cert-manager and External Secrets
	$(B)/up.sh --phase 4

phase5: ## + observability hub, spokes, Hubble relay
	$(B)/up.sh --phase 5

up: ## up to UP_PHASE with ENABLED_CLUSTERS (config/klu.env, or make up ENABLED_CLUSTERS="workload-01")
	$(B)/up.sh

down-clusters: ## delete only the Cluster API clusters
	$(B)/down.sh --clusters-only

down: ## remove everything up created (PURGE_CACHE=1 also drops the registry cache)
	$(B)/down.sh $(if $(filter 1,$(PURGE_CACHE)),--purge-cache,)

recover: ## after a restart of the management node container only
	$(B)/up.sh --recover

verify: ## live checks for the recorded phase
	$(B)/verify.sh all

verify-phase1: ## live checks, phase 1
	$(B)/verify.sh phase1

verify-phase2: ## live checks, phases 1-2
	$(B)/verify.sh phase2

verify-phase3: ## live checks, phases 1-3
	$(B)/verify.sh phase3

verify-phase4: ## live checks, phases 1-4
	$(B)/verify.sh phase4

verify-phase5: ## live checks, phases 1-5
	$(B)/verify.sh phase5

static: ## every static gate (no Docker needed)
	$(T)/run.sh

lint: ## yamllint and shellcheck
	yamllint -c .yamllint.yaml .
	shellcheck -x -S style $$(find bootstrap tests -name '*.sh' | sort)

render: ## render the fleet offline, validate it, rewrite config/images.lock
	$(T)/render.sh --write-images-lock

schemas: ## CRD JSON schemas for kubeconform
	$(T)/schemas.sh

test: ## bats tests of the bootstrap scripts
	bats tests/bats

secrets-scan: ## gitleaks on the working tree and the git history
	gitleaks dir --config .gitleaks.toml --no-banner --redact .
	gitleaks git --config .gitleaks.toml --no-banner --redact .

doctor: ## show containers, clusters and Flux state
	$(B)/verify.sh doctor

diagnose: ## korb findings for the control cluster and every enabled cluster (CLUSTER=<name> for one)
	$(B)/diagnose.sh $(CLUSTER)

resources: ## docker stats snapshot, saved to docs/measured/phase-N.txt
	@n=$$(cat .state/phase 2>/dev/null || echo 0); docker stats --no-stream | tee docs/measured/phase-$$n.txt

purge-secrets: ## delete .secrets/ after a typed confirmation
	@read -r -p 'type "purge" to delete .secrets/: ' a; [[ "$$a" == purge ]] || { echo aborted; exit 1; }
	rm -rf -- .secrets
