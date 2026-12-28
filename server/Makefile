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
PROVIDERS := src/providers/local.c src/providers/policy.c src/providers/protocol.c src/providers/adapter.c src/providers/budget.c src/providers/tooken.c src/storage/seal.c src/integrations/mcp_access.c
CORE := src/core/config.c src/integrations/telegram.c src/integrations/telegram_audience.c src/modules/setup/setup.c $(PROVIDERS) src/integrations/http.c
BOT_API := src/integrations/bot_api.c src/integrations/markdown.c src/integrations/buttons.c
GATEWAY := src/apps/gateway.c src/storage/db.c src/storage/video.c $(BOT_API) $(CORE)
MARKET := src/modules/market/market.c src/modules/market/candles.c src/modules/market/strategy.c src/modules/market/replay.c src/modules/market/brief.c src/integrations/spot.c
WORKER := src/apps/worker.c src/apps/studio.c src/apps/studio_writer.c $(MARKET) src/apps/learning.c src/modules/editorial/editorial.c src/integrations/channel.c src/modules/office/office.c src/integrations/office.c src/apps/automation.c src/modules/materials/materials.c src/core/memory.c src/apps/tools.c src/storage/db.c src/storage/video.c $(BOT_API) src/core/config.c src/modules/setup/setup.c $(PROVIDERS) src/integrations/http.c src/integrations/dialog.c $(REGISTRY) \
          src/modules/initiative/review.c src/apps/content.c src/apps/mcp_setup.c src/integrations/mcp_oauth.c src/integrations/research.c
LIB := $(CHTTPX)/libchttpx.so
RPATH := -Wl,-rpath,'$$ORIGIN/../$(CHTTPX)'

.PHONY: build fmt-check test smoke
build: $(OUT)/gateway $(OUT)/worker $(OUT)/scheduler $(OUT)/trade-executor $(OUT)/telegram-poll

SERVER := $(wildcard src/server/*.c src/integrations/walt/*.c) src/storage/seal.c src/core/config.c \
          src/integrations/http.c src/modules/market/candles.c src/modules/market/strategy.c
.PHONY: server test-server server-tsan
server: $(OUT)/atlas-server
$(OUT)/atlas-server: $(SERVER) $(filter %.h,$(SOURCES)) $(LIB) Makefile
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) $(SERVER) $(LDFLAGS) -L$(CHTTPX) $(RPATH) -lchttpx -lhiredis $(LDLIBS) -o $@

test-server:
	sh tests/server.sh

server-tsan:
	mkdir -p build-tsan
	$(CC) $(WARN) -fno-pie -DATLAS_SERVER_TSAN -c tests/tsan_main.c -o build-tsan/server-main.o
	$(MAKE) OUT=build-tsan CFLAGS="-O1 -g -fsanitize=thread -fno-pie -no-pie" \
		LDFLAGS="-Wl,--wrap=main build-tsan/server-main.o" server
	python3 -B tests/server_threads.py

POLLER := src/apps/telegram_poll.c $(BOT_API) src/core/config.c src/integrations/http.c
$(OUT)/telegram-poll: $(POLLER) $(filter %.h,$(SOURCES)) Makefile
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) $(POLLER) $(LDFLAGS) $(LDLIBS) -o $@

TRADE := src/apps/trade_executor.c src/integrations/walt/oauth.c src/integrations/walt/client.c \
	src/integrations/walt/session.c src/storage/seal.c \
	src/modules/market/strategy.c src/modules/market/candles.c src/integrations/walt/signal.c src/integrations/walt/time.c \
         src/storage/db.c src/storage/video.c $(BOT_API) src/core/config.c src/integrations/http.c
$(OUT)/trade-executor: $(TRADE) $(filter %.h,$(SOURCES)) $(LIB) Makefile
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) $(TRADE) $(LDFLAGS) -L$(CHTTPX) $(RPATH) -lchttpx $(LDLIBS) -o $@

SCHEDULER := src/apps/scheduler.c src/storage/db.c src/storage/video.c $(BOT_API) src/core/config.c src/integrations/http.c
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

$(OUT)/market-patterns-test: tests/market_patterns.c src/modules/market/strategy.c src/modules/market/strategy.h Makefile
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) $(filter %.c,$^) $(LDFLAGS) -ljansson -o $@

$(OUT)/post-format-test: tests/post_format.c src/server/post_format.c src/server/post_format.h Makefile
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) $(filter %.c,$^) $(LDFLAGS) -ljansson -o $@

$(OUT)/bot-api-test: tests/bot_api.c $(BOT_API) $(filter %.h,$(SOURCES)) Makefile
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) tests/bot_api.c $(BOT_API) $(LDFLAGS) -ljansson -o $@

$(OUT)/poll-test: tests/poll.c $(POLLER) $(filter %.h,$(SOURCES)) Makefile
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) tests/poll.c $(BOT_API) src/core/config.c $(LDFLAGS) $(LDLIBS) -o $@

$(OUT)/market-brief-test: tests/market_brief.c src/modules/market/brief.c src/modules/market/candles.c src/modules/market/strategy.c $(filter %.h,$(SOURCES))
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) $(filter %.c,$^) $(LDFLAGS) -ljansson -o $@

test: $(OUT)/unit $(OUT)/market-test $(OUT)/market-patterns-test $(OUT)/post-format-test $(OUT)/market-brief-test $(OUT)/bot-api-test $(OUT)/poll-test
	$(OUT)/unit
	$(OUT)/market-test
	$(OUT)/market-patterns-test
	$(OUT)/post-format-test
	$(OUT)/market-brief-test
	$(OUT)/bot-api-test
	$(OUT)/poll-test

.PHONY: test-transport test-direct test-tooken test-mcp
test-mcp: build examples
	python3 tests/mcp_setup.py

test-tooken: build
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) tests/tooken.c $(filter-out src/integrations/http.c,$(CORE)) $(LDFLAGS) $(LDLIBS) -o $(OUT)/tooken
	python3 tests/tooken.py $(OUT)/tooken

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

.PHONY: education studio-module
studio-module:
	@mkdir -p build/modules/studio
	$(CC) $(WARN) $(CFLAGS) -fPIC -shared -Iinclude src/modules/studio/module.c -ljansson -o build/modules/studio/module.so
	cp src/modules/studio/*.json build/modules/studio/

.PHONY: studio-doctor test-studio test-studio-diversity test-studio-telegram studio-demo studio-acceptance studio-image
test-studio-telegram:
	sh tests/studio_telegram.sh
studio-acceptance: test-studio test-studio-diversity test-studio-telegram

# Use the project's pinned build environment on a host without media libraries.
STUDIO_NATIVE ?= $(if $(wildcard /.dockerenv),1,0)
ifeq ($(STUDIO_NATIVE),0)
studio-image:
	docker build --target builder -t atlas-check:studio-offline .
studio-doctor test-studio test-studio-diversity studio-demo studio-acceptance: studio-image
	sh scripts/studio/offline.sh $@
else
STUDIO_RUN = PYTHONPATH=scripts OPENBLAS_NUM_THREADS=1 python3 -B
studio-doctor:
	$(STUDIO_RUN) -m studio.cli doctor
test-studio:
	$(STUDIO_RUN) -m unittest discover -s tests -p 'studio_*test*.py'
test-studio-diversity:
	$(STUDIO_RUN) -m studio.diversity
	$(STUDIO_RUN) -m studio.cli compare
studio-demo:
	$(STUDIO_RUN) -m studio.cli R01
studio-acceptance:
	$(STUDIO_RUN) -m studio.cli all
endif

education:
	@mkdir -p build/modules/education
	$(CC) $(WARN) $(CFLAGS) -fPIC -shared -Iinclude $(EDUCATION_SOURCES) -ljansson -o build/modules/education/module.so
	cp $(EDUCATION)/*.json build/modules/education/

examples: education studio-module
	@mkdir -p build/modules/project
	$(CC) $(WARN) $(CFLAGS) -fPIC -shared -Iinclude src/modules/project/module.c -ljansson -o build/modules/project/module.so
	cp src/modules/project/*.json examples/echo/text.json build/modules/project/
	@mkdir -p build/modules/echo build/modules/lesson build/modules/remote
	$(CC) $(WARN) -fPIC -shared -Iinclude examples/codec.c -o build/codec.so
	$(CC) $(WARN) -fPIC -shared -Iinclude examples/echo/module.c -o build/modules/echo/module.so
	cp examples/echo/*.json build/modules/echo/
	cp examples/lesson/* examples/echo/text.json build/modules/lesson/
	cp examples/remote/* examples/echo/text.json build/modules/remote/

test-sdk: build
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) tests/tool_definitions.c $(LDFLAGS) -ljansson -o $(OUT)/tool-definitions-test
	$(OUT)/tool-definitions-test
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) tests/registry.c $(REGISTRY) src/core/config.c src/integrations/http.c $(LDFLAGS) $(LDLIBS) -o $(OUT)/registry-test
	python3 tests/sdk.py $(OUT)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) tests/access.c src/integrations/access.c $(LDFLAGS) $(LDLIBS) -o $(OUT)/access-test
	python3 tests/oauth_test.py $(OUT)/access-test
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) tests/education.c $(EDUCATION_SOURCES) $(LDFLAGS) -ljansson -o $(OUT)/education-test
	$(OUT)/education-test

migrate:
	psql -X -v ON_ERROR_STOP=1 -f migrations/telegram/apply.sql

dev-up:
	docker compose -f compose.legacy.yaml up --build -d

dev-down:
	docker compose -f compose.legacy.yaml down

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
.PHONY: telegram-setup telegram-up telegram-down telegram-ps telegram-check
telegram-setup telegram-up telegram-down telegram-ps telegram-check:
	python3 scripts/telegram_setup.py $(patsubst telegram-%,%,$@)

release-check:
	python3 scripts/release_check.py

release-tsan:
	mkdir -p build-tsan
	$(CC) $(WARN) -fno-pie -c tests/tsan_main.c -o build-tsan/main.o
	$(MAKE) OUT=build-tsan CFLAGS="-O1 -g -fsanitize=thread -fno-pie -no-pie" \
		LDFLAGS="-Wl,--wrap=main build-tsan/main.o" build-tsan/unit build-tsan/market-test \
		build-tsan/gateway build-tsan/trade-executor
	python3 tests/tsan.py
include src/modules/studio/probe.mk
endif
