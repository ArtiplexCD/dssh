SHELL := /bin/bash
METRICS_PATH ?= tmp/
ARGS ?=
RESULTS_ROOT ?= $(CURDIR)/results

.PHONY: \
	namespace_setup namespace_cleanup namespace_test \
	firecracker_build_cowrie_rootfs firecracker_remove_cowrie_rootfs \
	firecracker_build_sshesame_rootfs firecracker_remove_sshesame_rootfs \
	firecracker_parent firecracker_snapshot firecracker_clone firecracker_teardown \
	firecracker_cowrie_controller firecracker_sshesame_controller \
	firecracker_cowrie_honeynet firecracker_sshesame_honeynet \
	docker_cowrie_image docker_remove_cowrie_image \
	docker_sshesame_image docker_remove_sshesame_image \
	docker_clone docker_teardown \
	docker_cowrie_controller docker_sshesame_controller \
	docker_cowrie_honeynet docker_sshesame_honeynet \
	podman_cowrie_image podman_remove_cowrie_image \
	podman_sshesame_image podman_remove_sshesame_image \
	podman_clone podman_teardown \
	podman_cowrie_controller podman_sshesame_controller \
	podman_cowrie_honeynet podman_sshesame_honeynet \
	benchmark-single benchmark-concurrent benchmark-sustained benchmark-phased benchmark-all benchmark \
	metrics clean full_clean \ 
	firecracker_build_nginx_rootfs firecracker_remove_nginx_rootfs \
    docker_nginx_image docker_remove_nginx_image \
    podman_nginx_image podman_remove_nginx_image \
    docker_nginx_controller podman_nginx_controller firecracker_nginx_controller \
    docker_nginx_honeynet podman_nginx_honeynet firecracker_nginx_honeynet \
    benchmark-nginx-single benchmark-nginx-concurrent benchmark-nginx-sustained \
    benchmark-nginx-phased benchmark-nginx-all benchmark-sshesame-single benchmark-sshesame-concurrent \
	benchmark-sshesame-sustained benchmark-sshesame-phased benchmark-sshesame-all \
	benchmark-all-services benchmark-tpot tpot_setup tpot_teardown \
	analysis-validate analysis-plots analysis-stats analysis-tpot analysis-all

# ── namespace / OVS ────────────────────────────────────────────────────────────

namespace_setup:
	@echo "[+] Setting up honeynet namespace..."
	sudo -E bash namespace_setup.sh

namespace_cleanup:
	@echo "[+] Cleaning up honeynet namespace..."
	sudo -E bash namespace_cleanup.sh

namespace_test:
	@echo "[+] Setting up test namespace..."
	sudo -E bash namespace_test.sh

# ── Firecracker rootfs ─────────────────────────────────────────────────────────

firecracker_build_cowrie_rootfs:
	@echo "[+] Building Cowrie root filesystem image..."
	sudo -E bash scripts/firecracker_build_cowrie_rootfs.sh

firecracker_remove_cowrie_rootfs:
	@echo "[+] Removing Cowrie root filesystem image..."
	sudo rm -rf images/cowrie.ext4 images/cowrie-rootfs/

firecracker_build_sshesame_rootfs:
	@echo "[+] Building sshesame root filesystem image..."
	sudo -E bash scripts/firecracker_build_sshesame_rootfs.sh

firecracker_remove_sshesame_rootfs:
	@echo "[+] Removing sshesame root filesystem image..."
	sudo rm -rf images/sshesame.ext4 images/sshesame-rootfs/

firecracker_build_nginx_rootfs:
	@echo "[+] Building nginx root filesystem image..."
	sudo -E bash scripts/firecracker_build_nginx_rootfs.sh

firecracker_remove_nginx_rootfs:
	@echo "[+] Removing nginx root filesystem image..."
	sudo rm -rf images/nginx.ext4 images/nginx-rootfs/

# ── Firecracker lifecycle ──────────────────────────────────────────────────────

firecracker_parent:
	@if [ -z "$(word 2,$(MAKECMDGOALS))" ]; then \
	  echo "Usage: make firecracker_parent <instance_id>"; exit 1; fi
	@echo "[+] Booting parent microVM instance '$(word 2,$(MAKECMDGOALS))'..."
	sudo -E bash scripts/firecracker_parent.sh $(word 2,$(MAKECMDGOALS))

firecracker_snapshot:
	@if [ -z "$(word 2,$(MAKECMDGOALS))" ]; then \
	  echo "Usage: make firecracker_snapshot <parent_id>"; exit 1; fi
	@echo "[+] Taking snapshot of parent microVM '$(word 2,$(MAKECMDGOALS))'..."
	sudo -E bash scripts/firecracker_snapshot.sh $(word 2,$(MAKECMDGOALS))

firecracker_clone:
	@if [ -z "$(word 2,$(MAKECMDGOALS))" ]; then \
	  echo "Usage: make firecracker_clone <snapshot_id> [num_clones]"; exit 1; fi
	@echo "[+] Restoring Firecracker clone(s)..."
	sudo -E bash scripts/firecracker_clone.sh $(word 2,$(MAKECMDGOALS)) $(word 3,$(MAKECMDGOALS))

firecracker_teardown:
	@if [ -z "$(word 2,$(MAKECMDGOALS))" ]; then \
	  echo "[+] Tearing down all Firecracker VMs..."; \
	  sudo -E bash scripts/firecracker_teardown.sh all; \
	else \
	  echo "[+] Tearing down $(word 2,$(MAKECMDGOALS))..."; \
	  sudo -E bash scripts/firecracker_teardown.sh $(word 2,$(MAKECMDGOALS)); \
	fi

# ── Firecracker controllers ────────────────────────────────────────────────────

firecracker_cowrie_controller:
	@echo "[+] Starting controller (Firecracker, cowrie)..."
	sudo -E ip netns exec honeynet env \
		HONEYNET_BACKEND=firecracker \
		SNAPSHOT_ID=parent_cowrie \
		BRIDGE=br0 \
		PUBLIC_IP=192.168.1.10 \
		OVS_DB_SOCK=unix:/var/run/openvswitch-hn/db.sock \
		osken-manager controller.py

firecracker_sshesame_controller:
	@echo "[+] Starting controller (Firecracker, sshesame)..."
	sudo -E ip netns exec honeynet env \
		HONEYNET_BACKEND=firecracker \
		SNAPSHOT_ID=parent_sshesame \
		BRIDGE=br0 \
		PUBLIC_IP=192.168.1.10 \
		OVS_DB_SOCK=unix:/var/run/openvswitch-hn/db.sock \
		osken-manager controller.py

firecracker_nginx_controller:
	@echo "[+] Starting controller (Firecracker, nginx)..."
	sudo -E ip netns exec honeynet env \
		HONEYNET_BACKEND=firecracker \
		SNAPSHOT_ID=parent_nginx \
		CLONE_SVC_PORT=8080 \
		BRIDGE=br0 \
		PUBLIC_IP=192.168.1.10 \
		OVS_DB_SOCK=unix:/var/run/openvswitch-hn/db.sock \
		osken-manager controller.py

# ── Firecracker one-shot honeynet bring-up ─────────────────────────────────────

firecracker_cowrie_honeynet:
	$(MAKE) namespace_setup
	$(MAKE) firecracker_parent a
	$(MAKE) firecracker_snapshot a
	$(MAKE) firecracker_teardown a
	$(MAKE) firecracker_cowrie_controller

firecracker_sshesame_honeynet:
	$(MAKE) namespace_setup
	$(MAKE) firecracker_parent b
	$(MAKE) firecracker_snapshot b
	$(MAKE) firecracker_teardown b
	$(MAKE) firecracker_sshesame_controller

firecracker_nginx_honeynet:
	$(MAKE) namespace_setup
	$(MAKE) firecracker_build_nginx_rootfs
	$(MAKE) firecracker_parent  c
	$(MAKE) firecracker_snapshot c
	$(MAKE) firecracker_teardown c
	$(MAKE) firecracker_nginx_controller

# ── Docker images ──────────────────────────────────────────────────────────────

docker_cowrie_image:
	@echo "[+] Building Cowrie Docker image (cowrie:latest)..."
	sudo docker build -t cowrie:latest -f docker/Dockerfile.cowrie ./docker/

docker_remove_cowrie_image:
	@echo "[+] Removing Cowrie Docker image..."
	sudo docker rmi cowrie:latest 2>/dev/null || true

docker_sshesame_image:
	@echo "[+] Building sshesame Docker image (sshesame-docker:latest)..."
	sudo docker build -t sshesame-docker:latest -f docker/Dockerfile.sshesame ./docker/

docker_remove_sshesame_image:
	@echo "[+] Removing sshesame Docker image..."
	sudo docker rmi sshesame-docker:latest 2>/dev/null || true

docker_nginx_image:
	@echo "[+] Building nginx Docker image (nginx-baseline:latest)..."
	sudo docker build -t nginx-baseline:latest -f docker/Dockerfile.nginx ./docker/

docker_remove_nginx_image:
	@echo "[+] Removing nginx Docker image..."
	sudo docker rmi nginx-baseline:latest 2>/dev/null || true

# ── Docker clone lifecycle ─────────────────────────────────────────────────────

docker_clone:
	@echo "[+] Spawning Docker clone(s) (service=$${HN_SER:-cowrie})..."
	sudo -E bash scripts/docker_clone.sh $(word 2,$(MAKECMDGOALS))

docker_teardown:
	@if [ -z "$(word 2,$(MAKECMDGOALS))" ]; then \
	  echo "[+] Tearing down all Docker clones (service=$${HN_SER:-cowrie})..."; \
	  sudo -E bash scripts/docker_teardown.sh all; \
	else \
	  echo "[+] Tearing down Docker clone $(word 2,$(MAKECMDGOALS))..."; \
	  sudo -E bash scripts/docker_teardown.sh $(word 2,$(MAKECMDGOALS)); \
	fi

# ── Docker controller ──────────────────────────────────────────────────────────

docker_cowrie_controller:
	@echo "[+] Starting controller (Docker backend, cowrie)..."
	sudo -E ip netns exec honeynet env \
		HONEYNET_BACKEND=docker \
		BRIDGE=br0 \
		PUBLIC_IP=192.168.1.10 \
		OVS_DB_SOCK=unix:/var/run/openvswitch-hn/db.sock \
		osken-manager controller.py

docker_sshesame_controller:
	@echo "[+] Starting controller (Docker backend, sshesame)..."
	sudo -E ip netns exec honeynet env \
		HONEYNET_BACKEND=docker \
		HN_SER=sshesame \
		BRIDGE=br0 \
		PUBLIC_IP=192.168.1.10 \
		OVS_DB_SOCK=unix:/var/run/openvswitch-hn/db.sock \
		osken-manager controller.py

docker_nginx_controller:
	@echo "[+] Starting controller (Docker backend, nginx)..."
	sudo -E ip netns exec honeynet env \
		HONEYNET_BACKEND=docker \
		HN_SER=nginx \
		CLONE_SVC_PORT=8080 \
		BRIDGE=br0 \
		PUBLIC_IP=192.168.1.10 \
		OVS_DB_SOCK=unix:/var/run/openvswitch-hn/db.sock \
		osken-manager controller.py

# ── Docker one-shot honeynet bring-up ─────────────────────────────────────────

docker_cowrie_honeynet:
	$(MAKE) namespace_setup
	$(MAKE) docker_cowrie_image
	$(MAKE) docker_cowrie_controller

docker_sshesame_honeynet:
	$(MAKE) namespace_setup
	$(MAKE) docker_sshesame_image
	$(MAKE) docker_sshesame_controller

docker_nginx_honeynet:
	$(MAKE) namespace_setup
	$(MAKE) docker_nginx_image
	$(MAKE) docker_nginx_controller

# ── Podman images ──────────────────────────────────────────────────────────────

podman_cowrie_image:
	@echo "[+] Building Cowrie Podman image (cowrie-podman:latest)..."
	sudo podman build -t cowrie-podman:latest -f podman/Containerfile.cowrie ./podman/

podman_remove_cowrie_image:
	@echo "[+] Removing Cowrie Podman image..."
	sudo podman rmi cowrie-podman:latest 2>/dev/null || true

podman_sshesame_image:
	@echo "[+] Building sshesame Podman image (sshesame-podman:latest)..."
	sudo podman build -t sshesame-podman:latest -f podman/Containerfile.sshesame ./podman/

podman_remove_sshesame_image:
	@echo "[+] Removing sshesame Podman image..."
	sudo podman rmi sshesame-podman:latest 2>/dev/null || true

podman_nginx_image:
	@echo "[+] Building nginx Podman image (nginx-baseline-podman:latest)..."
	sudo podman build -t nginx-baseline-podman:latest -f podman/Containerfile.nginx ./podman/

podman_remove_nginx_image:
	@echo "[+] Removing nginx Podman image..."
	sudo podman rmi nginx-baseline-podman:latest 2>/dev/null || true

# ── Podman clone lifecycle ─────────────────────────────────────────────────────

podman_clone:
	@echo "[+] Spawning Podman clone(s) (service=$${HN_SER:-cowrie})..."
	sudo -E bash scripts/podman_clone.sh $(word 2,$(MAKECMDGOALS))

podman_teardown:
	@if [ -z "$(word 2,$(MAKECMDGOALS))" ]; then \
	  echo "[+] Tearing down all Podman clones (service=$${HN_SER:-cowrie})..."; \
	  sudo -E bash scripts/podman_teardown.sh all; \
	else \
	  echo "[+] Tearing down Podman clone $(word 2,$(MAKECMDGOALS))..."; \
	  sudo -E bash scripts/podman_teardown.sh $(word 2,$(MAKECMDGOALS)); \
	fi

# ── Podman controller ──────────────────────────────────────────────────────────

podman_cowrie_controller:
	@echo "[+] Starting controller (Podman backend, cowrie)..."
	sudo -E ip netns exec honeynet env \
		HONEYNET_BACKEND=podman \
		BRIDGE=br0 \
		PUBLIC_IP=192.168.1.10 \
		OVS_DB_SOCK=unix:/var/run/openvswitch-hn/db.sock \
		osken-manager controller.py

podman_sshesame_controller:
	@echo "[+] Starting controller (Podman backend, sshesame)..."
	sudo -E ip netns exec honeynet env \
		HONEYNET_BACKEND=podman \
		HN_SER=sshesame \
		BRIDGE=br0 \
		PUBLIC_IP=192.168.1.10 \
		OVS_DB_SOCK=unix:/var/run/openvswitch-hn/db.sock \
		osken-manager controller.py

podman_nginx_controller:
	@echo "[+] Starting controller (Podman backend, nginx)..."
	sudo -E ip netns exec honeynet env \
		HONEYNET_BACKEND=podman \
		HN_SER=nginx \
		CLONE_SVC_PORT=8080 \
		BRIDGE=br0 \
		PUBLIC_IP=192.168.1.10 \
		OVS_DB_SOCK=unix:/var/run/openvswitch-hn/db.sock \
		osken-manager controller.py

# ── Podman one-shot honeynet bring-up ─────────────────────────────────────────

podman_cowrie_honeynet:
	$(MAKE) namespace_setup
	$(MAKE) podman_cowrie_image
	$(MAKE) podman_cowrie_controller

podman_sshesame_honeynet:
	$(MAKE) namespace_setup
	$(MAKE) podman_sshesame_image
	$(MAKE) podman_sshesame_controller

podman_nginx_honeynet:
	$(MAKE) namespace_setup
	$(MAKE) podman_nginx_image
	$(MAKE) podman_nginx_controller

# ── benchmarks ────────────────────────────────────────────────────────────────

benchmark-single:
	sudo -E RESULTS_ROOT="$(RESULTS_ROOT)" bash benchmarks/benchmark_single.sh $(ARGS)

benchmark-concurrent:
	sudo -E RESULTS_ROOT="$(RESULTS_ROOT)" bash benchmarks/benchmark_concurrent.sh $(ARGS)

benchmark-sustained:
	sudo -E RESULTS_ROOT="$(RESULTS_ROOT)" bash benchmarks/benchmark_sustained.sh $(ARGS)

benchmark-phased:
	sudo -E RESULTS_ROOT="$(RESULTS_ROOT)" bash benchmarks/benchmark_phased.sh $(ARGS)

benchmark-all:
	sudo -E RESULTS_ROOT="$(RESULTS_ROOT)" bash benchmarks/benchmark_all.sh $(ARGS)

benchmark: benchmark-all

benchmark-sshesame-single:
	sudo -E RESULTS_ROOT="$(RESULTS_ROOT)" bash benchmarks/benchmark_single_sshesame.sh $(ARGS)

benchmark-sshesame-concurrent:
	sudo -E RESULTS_ROOT="$(RESULTS_ROOT)" bash benchmarks/benchmark_concurrent_sshesame.sh $(ARGS)

benchmark-sshesame-sustained:
	sudo -E RESULTS_ROOT="$(RESULTS_ROOT)" bash benchmarks/benchmark_sustained_sshesame.sh $(ARGS)

benchmark-sshesame-phased:
	sudo -E RESULTS_ROOT="$(RESULTS_ROOT)" bash benchmarks/benchmark_phased_sshesame.sh $(ARGS)

benchmark-sshesame-all:
	sudo -E RESULTS_ROOT="$(RESULTS_ROOT)" bash benchmarks/benchmark_single_sshesame.sh $(ARGS)
	sudo -E RESULTS_ROOT="$(RESULTS_ROOT)" bash benchmarks/benchmark_concurrent_sshesame.sh $(ARGS)
	sudo -E RESULTS_ROOT="$(RESULTS_ROOT)" bash benchmarks/benchmark_sustained_sshesame.sh $(ARGS)

benchmark-nginx-single:
	sudo -E RESULTS_ROOT="$(RESULTS_ROOT)" bash benchmarks/benchmark_single_nginx.sh $(ARGS)

benchmark-nginx-concurrent:
	sudo -E RESULTS_ROOT="$(RESULTS_ROOT)" bash benchmarks/benchmark_concurrent_nginx.sh $(ARGS)

benchmark-nginx-sustained:
	sudo -E RESULTS_ROOT="$(RESULTS_ROOT)" bash benchmarks/benchmark_sustained_nginx.sh $(ARGS)

benchmark-nginx-phased:
	sudo -E RESULTS_ROOT="$(RESULTS_ROOT)" bash benchmarks/benchmark_phased_nginx.sh $(ARGS)

benchmark-nginx-all:
	sudo -E RESULTS_ROOT="$(RESULTS_ROOT)" bash benchmarks/benchmark_single_nginx.sh $(ARGS)
	sudo -E RESULTS_ROOT="$(RESULTS_ROOT)" bash benchmarks/benchmark_concurrent_nginx.sh $(ARGS)
	sudo -E RESULTS_ROOT="$(RESULTS_ROOT)" bash benchmarks/benchmark_sustained_nginx.sh $(ARGS)

benchmark-all-services:
	sudo -E RESULTS_ROOT="$(RESULTS_ROOT)" bash benchmarks/benchmark_all_services.sh $(ARGS)

tpot_setup:
	@echo "[+] Pulling T-Pot Cowrie image..."
	docker pull ghcr.io/telekom-security/cowrie:24.04.1

tpot_teardown:
	@echo "[+] Stopping T-Pot Cowrie container..."
	sudo -E bash scripts/tpot_stop.sh

benchmark-tpot:
	sudo -E RESULTS_ROOT="$(RESULTS_ROOT)" bash benchmarks/benchmark_tpot.sh $(ARGS)


metrics:
	@inputs="$(METRICS_PATH)"; \
	if [ "$(firstword $(MAKECMDGOALS))" = "metrics" ] && [ -n "$(word 2,$(MAKECMDGOALS))" ]; then \
	  inputs="$(wordlist 2,$(words $(MAKECMDGOALS)),$(MAKECMDGOALS))"; \
	fi; \
	echo "[+] Running metrics report for: $$inputs"; \
	python3 -m metrics.report $$inputs

# ── cleanup ────────────────────────────────────────────────────────────────────

clean:
	@echo "[+] Tearing down all Firecracker VMs..."
	sudo -E bash scripts/firecracker_teardown.sh all || true
	@echo "[+] Tearing down all Docker clones..."
	sudo -E bash scripts/docker_teardown.sh all || true
	HN_SER=sshesame sudo -E bash scripts/docker_teardown.sh all || true
	@echo "[+] Tearing down all Podman clones..."
	sudo -E bash scripts/podman_teardown.sh all || true
	HN_SER=sshesame sudo -E bash scripts/podman_teardown.sh all || true
	@echo "[+] Cleaning up honeynet namespace..."
	sudo -E bash namespace_cleanup.sh || true
	@echo "[+] Cleaning up temporary files..."
	sudo -E rm -rf snapshots tmp
	HN_SER=nginx sudo -E bash scripts/docker_teardown.sh all || true
	HN_SER=nginx sudo -E bash scripts/podman_teardown.sh all || true
	HN_SER=tpot sudo -E bash scripts/docker_teardown.sh all || true
	HN_SER=tpot sudo -E bash scripts/podman_teardown.sh all || true

full_clean: clean
	@echo "[+] Removing Cowrie Docker image..."
	sudo docker rmi cowrie:latest 2>/dev/null || true
	@echo "[+] Removing sshesame Docker image..."
	sudo docker rmi sshesame-docker:latest 2>/dev/null || true
	@echo "[+] Removing Cowrie Podman image..."
	sudo podman rmi cowrie-podman:latest 2>/dev/null || true
	@echo "[+] Removing sshesame Podman image..."
	sudo podman rmi sshesame-podman:latest 2>/dev/null || true
	@echo "[+] Removing Cowrie rootfs image..."
	sudo rm -rf images/cowrie.ext4 images/cowrie-rootfs/ || true
	@echo "[+] Removing sshesame rootfs image..."
	sudo rm -rf images/sshesame.ext4 images/sshesame-rootfs/ || true
	@echo "[+] Removing nginx Docker image..."
	sudo docker rmi nginx-baseline:latest 2>/dev/null || true
	@echo "[+] Removing nginx Podman image..."
	sudo podman rmi nginx-baseline-podman:latest 2>/dev/null || true
	@echo "[+] Removing nginx rootfs image..."
	sudo rm -rf images/nginx.ext4 images/nginx-rootfs/ || true

# ── analysis ──────────────────────────────────────────────────────────────────

analysis-validate:
	@echo "[+] Running data validation..."
	cd $(CURDIR) && python3 analysis/load_and_validate.py

analysis-plots:
	@echo "[+] Generating plots..."
	cd $(CURDIR) && python3 analysis/plot_spawn_boxplots.py
	cd $(CURDIR) && python3 analysis/plot_spawn_cdf.py
	cd $(CURDIR) && python3 analysis/plot_spawn_scatter.py
	cd $(CURDIR) && python3 analysis/plot_memory_cpu_timeseries.py
	cd $(CURDIR) && python3 analysis/plot_bar_summary.py
	cd $(CURDIR) && python3 analysis/plot_memory_cpu_dual.py
	cd $(CURDIR) && python3 analysis/plot_phases.py

analysis-stats:
	@echo "[+] Running statistical tests..."
	cd $(CURDIR) && python3 analysis/stats_tests.py

analysis-tpot:
	@echo "[+] Generating T-Pot comparison figure..."
	cd $(CURDIR) && python3 analysis/plot_tpot_comparison.py

analysis-all: analysis-validate analysis-plots analysis-stats analysis-tpot

%:
	@: