.PHONY: build install test check clean smoke terminal-smoke

BINARY := lazyxcode
VERSION ?= dev
BINDIR ?= $(HOME)/.local/bin
export VERSION

# Most UI tests need the main actor. Started all at once, they queue for it so long that waits and timeouts measured in
# real time expire. Running a few at a time takes as long overall. SwiftPM's equivalent flag is also experimental and
# hidden; toolchains without it reject the flag but ignore this variable.
export SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH ?= 4

build:
	bash scripts/build.sh

install: build
	install -d "$(BINDIR)"
	install -m 755 "$(BINARY)" "$(BINDIR)/$(BINARY)"

test:
	swift test

check:
	swift format lint --strict --recursive Sources Tests Package.swift
	swift test
	swift build
	bash scripts/test-cli.sh

smoke:
	LAZYXCODE_RELEASE_SMOKE=1 swift test --filter releaseSmoke

terminal-smoke:
	swift build
	python3 scripts/test-terminal.py "$$(swift build --show-bin-path)/lazyxcode"
	python3 scripts/test-terminal.py "$$(swift build --show-bin-path)/lazyxcode" 70 23

clean:
	swift package clean
	rm -f "$(BINARY)"
