# Template rendering and recipe validation (melange/apko run via tool containers).
# lint-recipes uses `melange compile` (validates the recipe); `melange lint` only checks built apks.
PKG_TMPLS := $(wildcard $(SERIES_DIR)/packages/*/melange.yaml.tmpl)
IMG_TMPLS := $(wildcard $(SERIES_DIR)/images/*.tmpl)

.PHONY: render lint-recipes

render:
	$(call logged, \
	  if [ -z "$(strip $(PKG_TMPLS) $(IMG_TMPLS))" ]; then echo "render: no templates found - nothing to do"; fi; \
	  for t in $(PKG_TMPLS); do \
	    n=$$(basename "$$(dirname "$$t")"); \
	    scripts/render.sh "$$t" $(VERSION_FILE) "$(OUT)/rendered/packages/$$n.yaml"; \
	  done; \
	  for t in $(IMG_TMPLS); do \
	    n=$$(basename "$$t" .tmpl); n=$${n%.yaml}; \
	    scripts/render.sh "$$t" $(VERSION_FILE) "$(OUT)/rendered/images/$$n.yaml"; \
	  done)

lint-recipes: render
	$(call logged, source scripts/lib/common.sh; \
	  shopt -s nullglob; n=0; \
	  for f in $(OUT)/rendered/packages/*.yaml; do n=$$((n+1)); tool melange -- compile "$$f" --arch "$$ARCH" >/dev/null; done; \
	  for f in $(OUT)/rendered/images/*.yaml; do n=$$((n+1)); tool apko -- show-config "$$f"; done; \
	  if [ $$n -eq 0 ]; then log_info "lint-recipes: no rendered recipes - nothing to lint"; fi)

# Package builds (melange, privileged container). Order matters: later packages depend on earlier ones.
PACKAGES := percona-valkey percona-valkey-docker-scripts percona-valkey-json percona-valkey-bloom percona-valkey-ldap percona-valkey-audit percona-valkey-search percona-valkey-bundle

.PHONY: packages $(addprefix pkg-,$(PACKAGES))

$(addprefix pkg-,$(PACKAGES)): pkg-%:
	$(call logged, MIN_GB=$(MIN_GB) scripts/check-disk.sh && scripts/melange-build.sh $*)

packages:
	$(foreach p,$(PACKAGES),$(MAKE) pkg-$(p) &&) true
