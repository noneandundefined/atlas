# Explicit opt-in only. This target is never a dependency of any demo or test.
.PHONY: studio-model-probe
studio-model-probe: $(OUT)/studio-probe
	PYTHONPATH=scripts python3 -m studio.catalog_probe $(OUT)/studio-probe

$(OUT)/studio-probe: src/modules/studio/probe.c $(CORE) $(filter %.h,$(SOURCES)) Makefile
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(CFLAGS) $(WARN) $(filter %.c,$^) $(LDFLAGS) $(LDLIBS) -o $@
