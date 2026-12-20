# pve-patchpilot -- developer shortcuts. Installing on a PVE host: ./install.sh (see README.md)
SHELL := /bin/bash
SCRIPTS := bin/pve-patchpilot lib/pve-patchpilot/*.sh install.sh tools/*.sh tests/run.sh

.PHONY: test lint check release-test e2e install uninstall
test:
	bash tests/run.sh
lint:
	shellcheck -x -S warning -e SC1090,SC1091,SC2034 $(SCRIPTS)
	python3 -m py_compile lib/pve-patchpilot/*.py
release-test:
	bash tests/release-test.sh
check: lint test release-test
e2e:
	tests/e2e.sh
install:
	./install.sh
uninstall:
	./install.sh --uninstall
