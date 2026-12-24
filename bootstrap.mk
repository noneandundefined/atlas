CHTTPX_REV := 50a20e6a5bcb5f8402c600024eff16e14e9993f5
CHTTPX := .deps/libchttpx
PKGS := libcurl libcjson libpq libnghttp2 zlib openssl jansson
FORMAT := clang-format-19

.PHONY: bootstrap
bootstrap:
	@for tool in $(CC) git pkg-config python3 $(FORMAT); do \
	    command -v $$tool >/dev/null || { echo "Missing tool: $$tool"; exit 1; }; \
	done
	pkg-config --print-errors --exists $(PKGS)
	@if [ ! -e $(CHTTPX) ]; then git init -q $(CHTTPX); fi
	@test -d $(CHTTPX)/.git || { echo "Expected a dedicated libchttpx checkout"; exit 1; }
	@if ! git -C $(CHTTPX) rev-parse --verify HEAD >/dev/null 2>&1; then \
	    git -C $(CHTTPX) fetch --depth 1 https://github.com/netcorelink/libchttpx.git $(CHTTPX_REV) && \
	    git -C $(CHTTPX) checkout --detach FETCH_HEAD; \
	fi
	@test "$$(git -C $(CHTTPX) rev-parse HEAD)" = "$(CHTTPX_REV)" || { echo "Unexpected libchttpx revision"; exit 1; }
	git -C $(CHTTPX) diff --quiet HEAD -- include src Makefile
	$(MAKE) -C $(CHTTPX) TLS=1 OBJDIR=.out-tls libchttpx.so
