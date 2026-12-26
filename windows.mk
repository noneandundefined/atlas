# Native GNU Make on Windows delegates Linux build and execution to WSL.
WSL := wsl.exe -d Ubuntu --exec
.DEFAULT_GOAL := build
.PHONY: build bootstrap fmt-check test smoke sanitize tsan integration e2e demo dev-up dev-down migrate test-sdk test-direct module
unexport NAME
export ATLAS_MODULE_NAME := $(value NAME)
export WSLENV := $(WSLENV):ATLAS_MODULE_NAME

module:
	$(WSL) python3 scripts/module.py
build bootstrap:
	$(WSL) docker build --target builder -t atlas-check:local .

fmt-check test smoke sanitize tsan test-sdk test-direct: build
	$(WSL) docker run --rm --network none atlas-check:local make $@

integration e2e demo:
	$(WSL) sh tests/integration.sh

dev-up:
	$(WSL) docker compose up --build -d

dev-down:
	$(WSL) docker compose down

migrate:
	$(WSL) docker compose run --rm migrate

.PHONY: release-check
release-check:
	$(WSL) python3 scripts/release_check.py

.PHONY: profile-demo profile-personal profile-channel profile-check handoff
profile-demo profile-personal profile-channel profile-check:
	$(WSL) python3 scripts/profile.py $(patsubst profile-%,%,$@)

handoff:
	$(WSL) python3 scripts/handoff_check.py

.PHONY: telegram-setup telegram-up telegram-down telegram-ps telegram-check
telegram-setup telegram-up telegram-down telegram-ps telegram-check:
	$(WSL) python3 scripts/telegram_setup.py $(patsubst telegram-%,%,$@)
