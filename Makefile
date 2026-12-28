# The method's Definition of Done gate (docs/method.md). CI runs the same target.

MARKDOWNLINT_VERSION ?= 0.24.0
# make openshift (story G.38): bats-core from npm, pinned as markdownlint is.
BATS_VERSION ?= 1.13.0
OPENSHIFT_REPORT ?= test/openshift/.report
PYTHON ?= python3
# make live's own kind cluster: never the lab you keep (api-gw-lab).
LIVE_CLUSTER ?= api-gw-live
# make live-upgrade: the git ref of the chart it upgrades from (story G.10).
FROM ?= origin/main
# make live-mesh: the Istio version its lab starts on (story G.40).
MESH_FROM ?= 1.27.9

.PHONY: verify lint links method test charts golden lab-up lab-test lab-down live live-upgrade live-mesh openshift

verify: lint links method test charts ## Everything a PR must pass

lint: ## markdownlint with .markdownlint.yaml
	npx --yes markdownlint-cli2@$(MARKDOWNLINT_VERSION) "**/*.md" "#node_modules" "#hack/lab/.state" "#test/openshift/.report"

links: ## every relative Markdown link resolves
	$(PYTHON) hack/check_method.py links

method: ## roadmap, planning-doc and ADR rules; a test or a dated exemption per scenario
	$(PYTHON) hack/check_method.py repo
	$(PYTHON) hack/check_images.py

test: ## tests for the method checks themselves
	$(PYTHON) -m unittest discover -s hack -p 'test_*.py'

charts: ## render tests and CRD validation for the charts (needs helm, yq, go)
	go test ./hack/...
	hack/chart-render-tests.sh

golden: ## regenerate the parent golden after an INTENTIONAL chart change
	UPDATE_GOLDEN=1 hack/chart-render-tests.sh

lab-up: ## the G.19 kind lab (hack/lab/README.md); ISTIO_VERSION, TO_SRC, TO_IMAGE
	hack/lab/lab.sh up

lab-test: ## every lab check; results in hack/lab/.state/
	hack/lab/lab.sh test

lab-down: ## delete the lab cluster
	hack/lab/lab.sh down

# Stories DX.3 and G.10: what CI runs on every pull request; G.40: what the
# mesh workflow runs. Each makes its own lab, runs the lab.sh steps given (with
# the settings given), and deletes the lab after, also on a failure; it
# refuses a cluster that exists, so it never deletes one it did not make.
# Exit 1 when any step or check fails.
live_run = @export CLUSTER='$(LIVE_CLUSTER)' FROM='$(FROM)' $(2); \
	if kind get clusters 2>/dev/null | grep -qx "$$CLUSTER"; then \
	  echo "make $@: the kind cluster $$CLUSTER exists; make $@ makes its own and deletes it. Set LIVE_CLUSTER." >&2; exit 2; \
	fi; \
	trap 'rc=$$?; [ $$rc = 0 ] || hack/lab/lab.sh dump; hack/lab/lab.sh down; exit $$rc' EXIT; \
	for step in $(1); do \
	  hack/lab/lab.sh $$step || { echo "make $@: lab.sh $$step failed" >&2; exit 1; }; \
	done

live live-upgrade live-mesh: SHELL := /bin/bash
live: ## the live suite on a new lab: up, mto, chart, chart-test, down (hack/lab/README.md)
	$(call live_run,up mto chart chart-test)
live-upgrade: ## the chart of FROM, upgraded to this tree's and rolled back, then the live suite (hack/lab/README.md)
	$(call live_run,up mto chart-from upgrade-test chart chart-test)
live-mesh: ## two kind nodes on Istio MESH_FROM: up, mto, chart, chart-test, ops-test, down (hack/lab/README.md)
	$(call live_run,up mto chart chart-test ops-test,LAB_NODES=2 ISTIO_VERSION='$(MESH_FROM)')

# Story G.38: the acceptance suite on an OpenShift cluster where the public
# tutorial ran (test/openshift/README.md). It makes its own objects and
# deletes them after, also on a failure. The TAP output, a JUnit report,
# versions.md and cleanup.txt go to OPENSHIFT_REPORT. Exit 1 when a case fails.
openshift: SHELL := /bin/bash
openshift: ## the OpenShift acceptance suite (test/openshift/README.md); needs a cluster admin login
	@set -o pipefail; mkdir -p '$(OPENSHIFT_REPORT)'; \
	OPENSHIFT_REPORT='$(abspath $(OPENSHIFT_REPORT))' npx --yes bats@$(BATS_VERSION) --timing --formatter tap \
	  --report-formatter junit --output '$(OPENSHIFT_REPORT)' test/openshift | tee '$(OPENSHIFT_REPORT)/tap.txt'
