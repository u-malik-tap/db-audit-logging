.PHONY: test test-linux test-windows test-infra test-lambda lint fmt clean

# Tools: shellcheck, bats, pwsh (+ Pester 5.5+), terraform, python3
PWSH ?= pwsh

test: lint test-linux test-windows test-lambda test-infra
	@echo "all suites passed"

lint:
	shellcheck -x linux/db-logs-to-s3.sh linux/install.sh infra/scripts/*.sh

test-linux:
	bats linux/test

test-windows:
	$(PWSH) -NoProfile -Command "Import-Module Pester -MinimumVersion 5.5; \
	  \$$c = New-PesterConfiguration; \$$c.Run.Path = 'windows/tests'; \$$c.Run.Exit = \$$true; \
	  \$$c.Output.Verbosity = 'Minimal'; Invoke-Pester -Configuration \$$c"

test-lambda:
	cd infra/modules/monitoring/lambda && python3 -m unittest test_heartbeat_check

test-infra:
	cd infra && terraform fmt -check -recursive
	cd infra/stack && terraform init -backend=false -input=false >/dev/null && terraform validate

fmt:
	cd infra && terraform fmt -recursive

clean:
	rm -rf infra/stack/.terraform infra/modules/monitoring/.build
