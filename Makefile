# Repository entry points. Server recipes run with server/ as the working directory.
.DEFAULT_GOAL := build
.PHONY: client test-client
client:
	npm --prefix client run build

test-client:
	npm --prefix client run test:isolated

SERVER_GOALS := $(sort build server $(filter-out client test-client,$(MAKECMDGOALS)))
.PHONY: $(SERVER_GOALS)
$(SERVER_GOALS):
	$(MAKE) -C server $@
