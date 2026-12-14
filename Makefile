# Shortcuts for the commands used in every session. `make` (or `make help`) lists them.
# Recipes start with ">" instead of a tab (.RECIPEPREFIX), so copy/paste and editors can't break them.
# Where to run: lint/render/cost/tunnel/fetch = laptop (WSL); loadtest/results/test/status = VM.
.RECIPEPREFIX := >
SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
.DEFAULT_GOAL := help

CHART    := charts/vllm
NS       := llm
HOST     ?= llm-gpu
NAME     ?=
PROFILE  ?=
ARGS     ?=
TESTS    ?=
PRICE    ?= 0.684

.PHONY: help lint render loadtest results test cost cost-md tunnel fetch status

help: ## list the targets
> @grep -E '^[a-z-]+:.*## ' $(MAKEFILE_LIST) | awk -F':.*## ' '{printf "  make %-9s %s\n", $$1, $$2}'
> @echo "  e.g. make test NAME=dry-smoke PROFILE=smoke   ·   make test NAME=t4-ramp PROFILE=ramp ARGS='STAGE_SECONDS=300'"

lint: ## laptop: helm lint + render (incl. values-timeslice.yaml if present), bash/shellcheck, python, JSON
> helm lint $(CHART)
> helm template vllm $(CHART) -n $(NS) > /dev/null && echo "render OK (values.yaml)"
> if [[ -f $(CHART)/values-timeslice.yaml ]]; then \
>   helm template vllm $(CHART) -n $(NS) -f $(CHART)/values-timeslice.yaml > /dev/null && echo "render OK (values-timeslice.yaml)"; fi
> for f in scripts/*.sh loadtest/*.sh; do bash -n "$$f"; done && echo "bash -n OK"
> if command -v shellcheck >/dev/null; then shellcheck -S warning scripts/*.sh loadtest/*.sh && echo "shellcheck OK (warnings+)"; else echo "shellcheck not installed: skipped"; fi
> python3 -m py_compile scripts/*.py && echo "python OK"
> for f in $(CHART)/dashboards/*.json loadtest/*.json; do jq empty "$$f"; done && echo "JSON OK"

render: ## laptop: print the rendered vllm chart (VALUES=charts/vllm/values-timeslice.yaml to add an overlay)
> helm template vllm $(CHART) -n $(NS) $(if $(VALUES),-f $(VALUES))

loadtest: ## VM: k6 Job -> results/raw/NAME/   (NAME=… PROFILE=smoke|warmup|baseline|ramp|steady [ARGS='K=V …'])
> @[[ -n "$(NAME)" && -n "$(PROFILE)" ]] || { echo "usage: make loadtest NAME=<test> PROFILE=<profile> [ARGS='KEY=VALUE ...']"; exit 1; }
> ./loadtest/run.sh $(NAME) $(PROFILE) $(ARGS)

results: ## VM: Prometheus numbers for a finished test (NAME=…)
> @[[ -n "$(NAME)" ]] || { echo "usage: make results NAME=<test>"; exit 1; }
> ./scripts/collect-results.sh $(NAME)

test: ## VM: loadtest + results in one go (even if k6 thresholds failed)
> @[[ -n "$(NAME)" && -n "$(PROFILE)" ]] || { echo "usage: make test NAME=<test> PROFILE=<profile> [ARGS='KEY=VALUE ...']"; exit 1; }
> ./loadtest/run.sh $(NAME) $(PROFILE) $(ARGS) || true
> ./scripts/collect-results.sh $(NAME)

cost: ## laptop/VM: $ per 1k requests + per 1M tokens (TESTS='t2 t3' to choose, PRICE=0.684)
> python3 scripts/cost-per-1k.py --price $(PRICE) $(TESTS)

cost-md: ## same as cost, as a Markdown table for results/results.md
> python3 scripts/cost-per-1k.py --price $(PRICE) --markdown $(TESTS)

tunnel: ## laptop: SSH tunnels to Argo CD :8080, Grafana :3000, Prometheus :9090 (Ctrl-C closes)
> ./scripts/tunnel.sh $(HOST)

fetch: ## laptop: copy results/raw from the VM into this repo (same-named files are overwritten)
> mkdir -p results/raw
> scp -r -p "$(HOST):llm-serving-k8s/results/raw/." results/raw/
> git status --short results/

status: ## VM: Argo CD apps, scrape target, rules, alerts, dashboard (obs-check.sh status)
> ./scripts/obs-check.sh status