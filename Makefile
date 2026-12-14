# See docs/installation.md.
BINARY      := keytap
BUILT       := .build/release/$(BINARY)
INSTALL_DIR := /usr/local/bin
INSTALLED   := $(INSTALL_DIR)/$(BINARY)
# Where a new build waits while the installed one hands its secrets over; the path is fixed in the binary.
SUCCESSOR   := $(INSTALLED).new
CONFIG_DIR  := /usr/local/etc
CONFIG      := $(CONFIG_DIR)/$(BINARY).conf
CONFIG_SAMPLE := $(BINARY).conf.sample
CHECK_PATHS := /bin/sh scripts/check-paths.sh "$(CONFIG)"
COMPLETION_DIR := /usr/local/share/zsh/site-functions
COMPLETION  := $(COMPLETION_DIR)/_$(BINARY)
FORMAT_PATHS := Package.swift Sources Tests

# With only the Command Line Tools installed, SwiftPM does not find the Swift Testing macro plugin on its own.
TESTING_PLUGINS := $(shell xcode-select -p 2>/dev/null)/usr/lib/swift/host/plugins/testing
TEST_FLAGS := $(if $(wildcard $(TESTING_PLUGINS)),-Xswiftc -plugin-path -Xswiftc $(TESTING_PLUGINS))

# The caller's flags are added to the build's. LDFLAGS go to the clang driver that links, so -Wl,… works as usual.
BUILD_FLAGS := $(foreach flag,$(SWIFTFLAGS),-Xswiftc $(flag)) \
	$(foreach flag,$(LDFLAGS),-Xswiftc -Xclang-linker -Xswiftc $(flag))

# Line coverage of Sources/ that `make coverage` requires; docs/development.md#building-and-testing.
MIN_COVERAGE := 80
COVERAGE_REPORT := .build/coverage.lcov

.DEFAULT_GOAL := help
.PHONY: help build test coverage lint format smoke sign not-root install update verify uninstall purge clean

help:
	@echo "make build      build the release binary"
	@echo "                with SWIFTFLAGS=… or LDFLAGS=…: extra flags for the compiler or the linker"
	@echo "make test       run the tests"
	@echo "make coverage   run the tests, write $(COVERAGE_REPORT), fail below $(MIN_COVERAGE)% line coverage"
	@echo "make lint       check formatting and style"
	@echo "make format     format the sources in place"
	@echo "make smoke      run the built binary on cases that touch neither the Keychain nor the settings"
	@echo "make install    build, sign, install into $(INSTALL_DIR) (asks for sudo), verify"
	@echo "                with DESTDIR=<dir>: only copy the files under <dir>, for a package"
	@echo "make update     same as install; an installed build first hands its secrets over to the new one"
	@echo "make verify     check the installed binary and settings file"
	@echo "make uninstall  remove the binary, settings file and completion; secrets stay in the Keychain"
	@echo "make purge      delete every secret the tool stored, after you confirm"
	@echo "make clean      remove build products"

build:
	swift build -c release $(BUILD_FLAGS)

test:
	swift test $(TEST_FLAGS)

# SwiftPM puts the test bundle next to the directory it names with --show-codecov-path.
coverage:
	swift test $(TEST_FLAGS) --enable-code-coverage
	@codecov=$$(dirname "$$(swift test --show-codecov-path)"); \
	bundle=$$(ls -d "$$codecov"/../*.xctest | head -1); \
	set -- "$$bundle/Contents/MacOS/$$(basename "$$bundle" .xctest)" \
		-instr-profile "$$codecov/default.profdata" -ignore-filename-regex='(Tests|\.build)/'; \
	xcrun llvm-cov export -format=lcov "$$@" > $(COVERAGE_REPORT) || exit 1; \
	percent=$$(xcrun llvm-cov report "$$@" | awk '/^TOTAL/ { sub("%", "", $$10); print $$10 }'); \
	if awk "BEGIN { exit !($$percent >= $(MIN_COVERAGE)) }" 2>/dev/null; then \
		echo "ok    line coverage $$percent%, at least $(MIN_COVERAGE)%"; \
	else \
		echo "FAIL  line coverage $${percent:-unknown}%, below $(MIN_COVERAGE)%"; exit 1; \
	fi

lint:
	swift format lint --strict --recursive $(FORMAT_PATHS)

format:
	swift format format --in-place --recursive $(FORMAT_PATHS)

# Usage errors are caught before the settings file is read, so none of these needs an installation.
smoke: build
	@zsh -f Tests/completion.zsh
	@zsh -fc '"$$1" frobnicate 2>&1 | :; (( pipestatus[1] == 2 ))' _ "$(BUILT)" \
		&& echo "ok    usage exit code with a broken stderr pipe" \
		|| { echo "FAIL  usage exit code with a broken stderr pipe"; exit 1; }
	@failed=0; \
	expect() { want=$$1; shift; "$(BUILT)" "$$@" >/dev/null 2>&1; got=$$?; \
		if [ $$got -eq $$want ]; then echo "ok    $(BINARY) $$* -> $$want"; \
		else echo "FAIL  $(BINARY) $$* -> $$got, expected $$want"; failed=1; fi; }; \
	expect 0 help; \
	expect 0 --version; \
	expect 2; \
	expect 2 frobnicate; \
	expect 2 get; \
	expect 2 get svc account extra; \
	expect 2 set --no-cache svc; \
	version=$$("$(BUILT)" --version | sed 's/^$(BINARY) //'); \
	if grep -q "^## \[$$version\]" CHANGELOG.md; then echo "ok    version $$version is in CHANGELOG.md"; \
	else echo "FAIL  version $$version is not in CHANGELOG.md"; failed=1; fi; \
	exit $$failed

# Hardened runtime keeps other processes from injecting code into the binary or attaching a debugger.
sign: build
	codesign --sign - --force --options runtime $(BUILT)

# The hand-over moves the secrets of whoever runs it, and under sudo that is root, who has none: the installed build
# would find nothing to move, and the update would replace it and leave the user's secrets behind.
not-root:
	@if [ "$$(id -u)" -eq 0 ]; then \
		echo "Run this as yourself, not as root or with sudo: make asks for sudo where it needs it."; \
		exit 1; \
	fi

# The Keychain trusts a build by its signature, so a changed build could not read the secrets the installed one
# stored. The installed build therefore moves them to the new one before it is replaced.
# From the hand-over until the new build is in place, INT, TERM and HUP are ignored, so it cannot stop halfway.
# See docs/installation.md#updating.
# With DESTDIR set, the files are only staged under it for a package; see docs/installation.md#staging-for-a-package.
install: $(if $(DESTDIR),,not-root) sign
ifdef DESTDIR
	install -d "$${DESTDIR:?}$(INSTALL_DIR)" "$$DESTDIR$(CONFIG_DIR)" "$$DESTDIR$(COMPLETION_DIR)"
	install -m 755 $(BUILT) "$${DESTDIR:?}$(INSTALLED)"
	install -m 644 $(CONFIG_SAMPLE) "$${DESTDIR:?}$(CONFIG_DIR)/$(CONFIG_SAMPLE)"
	install -m 644 completions/_$(BINARY) "$${DESTDIR:?}$(COMPLETION)"
	@echo "Staged under $$DESTDIR; nothing was installed on this Mac."
else
	@$(CHECK_PATHS) --allow-missing "$(INSTALLED)"
	@set -e; for directory in $(INSTALL_DIR) $(CONFIG_DIR) $(COMPLETION_DIR); do \
		if [ ! -d $$directory ]; then \
			echo "sudo install -d -o root -g wheel -m 755 $$directory"; \
			sudo install -d -o root -g wheel -m 755 $$directory; \
		fi; \
	done
	@set -e; exec 9<"$(INSTALL_DIR)"; \
	/usr/bin/lockf -t 0 9 || { echo "Another keytap installation is in progress."; exit 1; }; \
	if [ -e $(SUCCESSOR) ] || [ -L $(SUCCESSOR) ]; then \
		echo "An unfinished update left $(SUCCESSOR). Check docs/installation.md before continuing."; \
		exit 1; \
	fi; \
	if [ ! -e $(INSTALLED) ]; then \
		echo "sudo install -o root -g wheel -m 755 $(BUILT) $(INSTALLED)"; \
		sudo install -o root -g wheel -m 755 $(BUILT) $(INSTALLED); \
	elif ! cmp -s $(BUILT) $(INSTALLED); then \
		echo "sudo install -o root -g wheel -m 755 $(BUILT) $(SUCCESSOR)"; \
		sudo install -o root -g wheel -m 755 $(BUILT) $(SUCCESSOR) || exit 1; \
		if ! $(CHECK_PATHS) "$(INSTALLED)" "$(SUCCESSOR)"; then \
			sudo rm -f $(SUCCESSOR); \
			exit 1; \
		fi; \
		echo "The installed build hands its secrets over to the new one; confirm with Touch ID."; \
		trap '' INT TERM HUP; \
		status=0; $(INSTALLED) handover || status=$$?; \
		if [ "$$status" -gt 4 ]; then \
			echo "Hand-over ended unexpectedly (status $$status). Both builds remain in place."; \
			echo "Check recovery copies and docs/installation.md before continuing."; \
			exit 1; \
		elif [ "$$status" -ne 0 ]; then \
			echo "sudo rm -f $(SUCCESSOR)"; \
			sudo rm -f $(SUCCESSOR); \
			echo "The update was stopped; the installed build stays in place."; \
			exit 1; \
		fi; \
		echo "sudo mv -f $(SUCCESSOR) $(INSTALLED)"; \
		if ! sudo mv -f $(SUCCESSOR) $(INSTALLED); then \
			echo "The hand-over is done, but the new build could not be moved into place: it is still $(SUCCESSOR)."; \
			echo "Until it is in place, reading a secret asks for the Mac password. Before running make again, finish with:"; \
			echo "  sudo mv -f $(SUCCESSOR) $(INSTALLED)"; \
			exit 1; \
		fi; \
	fi; \
	if [ ! -e $(CONFIG) ]; then \
		echo "sudo install -o root -g wheel -m 644 $(CONFIG_SAMPLE) $(CONFIG)"; \
		sudo install -o root -g wheel -m 644 $(CONFIG_SAMPLE) $(CONFIG); \
	fi; \
	if ! cmp -s completions/_$(BINARY) $(COMPLETION); then \
		echo "sudo install -o root -g wheel -m 644 completions/_$(BINARY) $(COMPLETION)"; \
		sudo install -o root -g wheel -m 644 completions/_$(BINARY) $(COMPLETION); \
	fi
	@$(MAKE) --no-print-directory verify
endif

update: install

verify:
	@failed=0; \
	verify_paths() { $(CHECK_PATHS) "$(INSTALLED)"; }; \
	check() { if eval "$$2" >/dev/null 2>&1; then echo "ok    $$1"; else echo "FAIL  $$1"; failed=1; fi; }; \
	check "$(INSTALLED) exists" '[ -f $(INSTALLED) ]'; \
	check "binary is owned by root:wheel with mode 755" '[ "$$(stat -f "%Su:%Sg %Lp" $(INSTALLED))" = "root:wheel 755" ]'; \
	check "$(INSTALL_DIR) is owned by root and not writable by others" '[ "$$(stat -f "%Su" $(INSTALL_DIR))" = root ] && [ $$(( 0$$(stat -f "%Lp" $(INSTALL_DIR)) & 022 )) -eq 0 ]'; \
	check "'$(BINARY)' on PATH is the installed binary" '[ "$$(command -v $(BINARY))" = "$(INSTALLED)" ]'; \
	check "no unfinished update is left behind ($(SUCCESSOR))" '[ ! -e $(SUCCESSOR) ]'; \
	check "zsh completion is installed ($(COMPLETION))" '[ -f $(COMPLETION) ]'; \
	check "$(CONFIG_DIR) is owned by root and not writable by others" '[ "$$(stat -f "%Su" $(CONFIG_DIR))" = root ] && [ $$(( 0$$(stat -f "%Lp" $(CONFIG_DIR)) & 022 )) -eq 0 ]'; \
	check "trusted paths and ACLs, valid settings, valid signature and hardened runtime" 'verify_paths'; \
	if [ -e $(CONFIG) ]; then \
		check "settings file is owned by root" '[ "$$(stat -f "%Su" $(CONFIG))" = root ]'; \
		check "settings file is not writable by group or others" '[ $$(( 0$$(stat -f "%Lp" $(CONFIG)) & 022 )) -eq 0 ]'; \
	else \
		echo "ok    no settings file, defaults apply"; \
	fi; \
	exit $$failed

uninstall:
	@set -e; if [ -d "$(INSTALL_DIR)" ]; then \
		exec 9<"$(INSTALL_DIR)"; \
		/usr/bin/lockf -t 0 9 || { echo "Another keytap installation is in progress."; exit 1; }; \
	fi; \
	if [ -x $(INSTALLED) ]; then \
		echo "Secrets that stay in the Keychain (service, account):"; \
		$(INSTALLED) list || true; \
		echo "To remove one, select its 'keychain-touchid secret' entry in the login keychain in Keychain Access."; \
	fi; \
	sudo rm -f $(INSTALLED) $(SUCCESSOR) $(CONFIG) $(COMPLETION)

# Deleting a Keychain item needs no authentication, so the question guards only against a slip of the hand.
# Uses the installed build, or the built one after an uninstall. See docs/installation.md#deleting-every-secret.
purge:
	@tool=$(INSTALLED); [ -x "$$tool" ] || tool=$(BUILT); \
	if [ ! -x "$$tool" ]; then echo "No build of $(BINARY) to do it with; run 'make build' first."; exit 1; fi; \
	"$$tool" purge

clean:
	rm -rf .build
