.PHONY: test conformance

DEPS_DIR := .deps
# Luassert v1.9.0 and Say v1.4.1.
LUASSERT_REV := 8d8dc8a54cc468048a128a867f6449a6c3fdd11a
SAY_REV := 45a3057e68c52b34ab59ef167efeb2340e356661
LUASSERT_DIR := $(DEPS_DIR)/luassert-$(LUASSERT_REV)
SAY_DIR := $(DEPS_DIR)/say-$(SAY_REV)
LUASSERT_MODULES := $(LUASSERT_DIR)/modules
TEST_LUA_PATH := $(abspath $(LUASSERT_MODULES))/?.lua;$(abspath $(LUASSERT_MODULES))/?/init.lua;$(abspath $(SAY_DIR))/src/?/init.lua;;
CONFORMANCE_DIR := $(DEPS_DIR)/mcp-conformance
CONFORMANCE_BIN := $(CONFORMANCE_DIR)/node_modules/.bin/conformance
CONFORMANCE_PACKAGE := @modelcontextprotocol/conformance@0.2.0-alpha.12

test: $(LUASSERT_MODULES)/luassert/init.lua $(SAY_DIR)/src/say/init.lua
	LUA_PATH='$(TEST_LUA_PATH)' nvim --headless --noplugin -u NONE -i NONE -l tests/run.lua $(SPEC)

$(LUASSERT_MODULES)/luassert/init.lua:
	git init --quiet "$(LUASSERT_DIR)"
	git -C "$(LUASSERT_DIR)" fetch --depth 1 https://github.com/lunarmodules/luassert.git $(LUASSERT_REV)
	git -C "$(LUASSERT_DIR)" checkout --quiet --detach FETCH_HEAD
	mkdir -p "$(LUASSERT_MODULES)"
	ln -sfn ../src "$(LUASSERT_MODULES)/luassert"

$(SAY_DIR)/src/say/init.lua:
	git init --quiet "$(SAY_DIR)"
	git -C "$(SAY_DIR)" fetch --depth 1 https://github.com/lunarmodules/say.git $(SAY_REV)
	git -C "$(SAY_DIR)" checkout --quiet --detach FETCH_HEAD

conformance: $(CONFORMANCE_BIN)
	sh tests/conformance/run.sh "$(CONFORMANCE_BIN)"

$(CONFORMANCE_BIN):
	npm install --prefix $(CONFORMANCE_DIR) --ignore-scripts --no-audit --no-fund --save-exact $(CONFORMANCE_PACKAGE)

.PHONY: format lint

format:
	stylua lua tests

lint:
	stylua --check lua tests
