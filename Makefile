ifeq ($(OS),Windows_NT)
include windows.mk
else
SHELL := /bin/sh
.DEFAULT_GOAL := build
include bootstrap.mk
OUT ?= build
VERSION := 0.2.0
WARN := -std=c17 -Wall -Wextra -Wpedantic -Werror
CPPFLAGS += -D_POSIX_C_SOURCE=200809L -DATLAS_VERSION='"$(VERSION)"' \
            -Iinclude -Isrc -isystem $(CHTTPX)/include $(shell pkg-config --cflags $(PKGS))
CFLAGS ?= -O2 -g
LDLIBS := $(shell pkg-config --libs $(PKGS)) -pthread -ldl -lyaml
SOURCES := $(shell find src tests include examples -type f \( -name '*.c' -o -name '*.h' \) 2>/dev/null)
REGISTRY := src/core/registry.c src/core/workflow.c src/core/dispatch.c src/integrations/mcp.c src/integrations/access.c
PROVIDERS := src/providers/local.c src/providers/policy.c src/providers/protocol.c src/providers/adapter.c src/providers/budget.c
CORE := src/core/config.c src/integrations/telegram.c src/modules/setup/setup.c $(PROVIDERS) src/integrations/http.c
GATEWAY := src/apps/gateway.c src/storage/db.c src/integrations/bot_api.c $(CORE)
MARKET := src/modules/market/market.c src/modules/market/candles.c src/modules/market/strategy.c src/modules/market/replay.c src/integrations/spot.c
WORKER := src/apps/worker.c $(MARKET) src/apps/learning.c src/modules/editorial/editorial.c src/integrations/channel.c src/modules/office/office.c src/integrations/office.c src/apps/automation.c src/modules/materials/materials.c src/core/memory.c src/apps/tools.c src/storage/db.c src/integrations/bot_api.c src/core/config.c src/modules/setup/setup.c $(PROVIDERS) src/integrations/http.c src/integrations/dialog.c $(REGISTRY) \
          src/modules/initiative/review.c
LIB := $(CHTTPX)/libchttpx.so
RPATH := -Wl,-rpath,'$$ORIGIN/../$(CHTTPX)'

.PHONY: build fmt-check test smoke
build: $(OUT)/gateway $(OUT)/worker $(OUT)/scheduler $(OUT)/trade-executor

TRADE := src/apps/trade_executor.c src/integrations/walt/oauth.c src/integrations/walt/client.c \
         src/storage/db.c src/integrations/bot_api.c src/core/config.c src/integrations/http.c
$(OUT)/trade-executor: $(TRADE) $(filter %.h,$(SOURCES)) $(LIB) Makefile
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) $(TRADE) $(LDFLAGS) -L$(CHTTPX) $(RPATH) -lchttpx $(LDLIBS) -o $@

SCHEDULER := src/apps/scheduler.c src/storage/db.c src/integrations/bot_api.c src/core/config.c src/integrations/http.c
$(OUT)/scheduler: $(SCHEDULER) $(filter %.h,$(SOURCES)) Makefile
	mkdir -p $(OUT)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) $(SCHEDULER) $(LDFLAGS) $(LDLIBS) -o $@

$(OUT)/worker: $(WORKER) $(filter %.h,$(SOURCES)) Makefile
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) $(WORKER) $(LDFLAGS) $(LDLIBS) -o $@

$(LIB):
	@echo "Run make bootstrap first"; exit 1

$(OUT)/gateway: $(GATEWAY) $(filter %.h,$(SOURCES)) $(LIB) Makefile
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) $(GATEWAY) $(LDFLAGS) -L$(CHTTPX) $(RPATH) -lchttpx $(LDLIBS) -o $@

fmt-check:
	$(FORMAT) --dry-run --Werror $(SOURCES)

$(OUT)/unit: tests/unit.c $(CORE) $(filter %.h,$(SOURCES)) Makefile
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) tests/unit.c $(CORE) $(LDFLAGS) $(LDLIBS) -o $@

$(OUT)/market-test: tests/market.c src/modules/market/candles.c src/modules/market/strategy.c src/modules/market/replay.c src/modules/market/candles.h src/modules/market/strategy.h Makefile
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) tests/market.c src/modules/market/candles.c src/modules/market/strategy.c src/modules/market/replay.c $(LDFLAGS) -ljansson -o $@

$(OUT)/bot-api-test: tests/bot_api.c src/integrations/bot_api.c src/integrations/bot_api.h src/integrations/http.h Makefile
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) tests/bot_api.c src/integrations/bot_api.c $(LDFLAGS) -o $@

test: $(OUT)/unit $(OUT)/market-test $(OUT)/bot-api-test
	$(OUT)/unit
	$(OUT)/market-test
	$(OUT)/bot-api-test

.PHONY: test-transport test-direct
test-direct: build examples
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) tests/direct.c $(CORE) $(LDFLAGS) $(LDLIBS) -o $(OUT)/direct
	python3 tests/direct.py $(OUT)/direct

test-transport: build test-direct
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) tests/transport.c $(CORE) $(LDFLAGS) $(LDLIBS) -o $(OUT)/transport
	$(OUT)/transport

smoke: build
	python3 tests/smoke.py $(OUT)/gateway

.PHONY: migrate dev-up dev-down integration sanitize tsan test-sdk module examples
unexport NAME
export ATLAS_MODULE_NAME := $(value NAME)

module:
	python3 scripts/module.py

EDUCATION := src/modules/education
EDUCATION_SOURCES := $(EDUCATION)/module.c $(EDUCATION)/lesson.c $(EDUCATION)/text.c

.PHONY: education
education:
	@mkdir -p build/modules/education
	$(CC) $(WARN) $(CFLAGS) -fPIC -shared -Iinclude $(EDUCATION_SOURCES) -ljansson -o build/modules/education/module.so
	cp $(EDUCATION)/*.json build/modules/education/

examples: education
	@mkdir -p build/modules/echo build/modules/lesson build/modules/remote
	$(CC) $(WARN) -fPIC -shared -Iinclude examples/codec.c -o build/codec.so
	$(CC) $(WARN) -fPIC -shared -Iinclude examples/echo/module.c -o build/modules/echo/module.so
	cp examples/echo/*.json build/modules/echo/
	cp examples/lesson/* examples/echo/text.json build/modules/lesson/
	cp examples/remote/* examples/echo/text.json build/modules/remote/

test-sdk: build
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) tests/registry.c $(REGISTRY) src/core/config.c src/integrations/http.c $(LDFLAGS) $(LDLIBS) -o $(OUT)/registry-test
	python3 tests/sdk.py $(OUT)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) tests/access.c src/integrations/access.c $(LDFLAGS) $(LDLIBS) -o $(OUT)/access-test
	python3 tests/oauth_test.py $(OUT)/access-test
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) tests/education.c $(EDUCATION_SOURCES) $(LDFLAGS) -ljansson -o $(OUT)/education-test
	$(OUT)/education-test

migrate:
	psql -X -v ON_ERROR_STOP=1 -f migrations/apply.sql

dev-up:
	docker compose up --build -d

dev-down:
	docker compose down

.PHONY: demo e2e integration
demo e2e: integration

integration:
	sh tests/integration.sh

sanitize:
	$(MAKE) OUT=build-asan CFLAGS="-O1 -g -fno-omit-frame-pointer -fsanitize=address,undefined" test smoke

tsan:
	$(MAKE) OUT=build-tsan CFLAGS="-O1 -g -fsanitize=thread -fno-pie -no-pie" test smoke

.PHONY: profile-demo profile-personal profile-channel profile-check handoff
profile-demo profile-personal profile-channel profile-check:
	python3 scripts/profile.py $(patsubst profile-%,%,$@)

handoff:
	python3 scripts/handoff_check.py

.PHONY: release-check release-tsan
release-check:
	python3 scripts/release_check.py

release-tsan:
	mkdir -p build-tsan
	$(CC) $(WARN) -fno-pie -c tests/tsan_main.c -o build-tsan/main.o
	$(MAKE) OUT=build-tsan CFLAGS="-O1 -g -fsanitize=thread -fno-pie -no-pie" \
		LDFLAGS="-Wl,--wrap=main build-tsan/main.o" build-tsan/unit build-tsan/market-test \
		build-tsan/gateway build-tsan/trade-executor
	python3 tests/tsan.py
endif
