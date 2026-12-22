# The method's Definition of Done gate (docs/method.md). CI runs the same target.

MARKDOWNLINT_VERSION ?= 0.24.0
PYTHON ?= python3

.PHONY: verify lint links method test charts golden lab-up lab-test lab-down

verify: lint links method test charts ## Everything a PR must pass

lint: ## markdownlint with .markdownlint.yaml
	npx --yes markdownlint-cli2@$(MARKDOWNLINT_VERSION) "**/*.md" "#node_modules" "#hack/lab/.state"

links: ## every relative Markdown link resolves
	$(PYTHON) hack/check_method.py links

method: ## roadmap, planning-doc and ADR rules; a test or a dated exemption per scenario
	$(PYTHON) hack/check_method.py repo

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
