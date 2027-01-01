# pve-patchpilot -- developer shortcuts. Installing on a PVE host: ./install.sh (see README.md)
SHELL := /bin/bash
SCRIPTS := bin/pve-patchpilot lib/pve-patchpilot/*.sh install.sh tools/*.sh tests/run.sh tests/unit.sh tests/unit/*.sh tests/kuma-test.sh tests/ha-test.sh

.PHONY: test lint check release-test deb deb-test e2e install uninstall
test:
	bash tests/run.sh
lint:
	shellcheck -x -S warning -e SC1090,SC1091,SC2034 $(SCRIPTS)
	python3 -m py_compile lib/pve-patchpilot/*.py tools/*.py
	shellcheck -s sh -S warning packaging/deb/postinst packaging/deb/prerm packaging/deb/postrm
	shellcheck -S warning tests/deb-test.sh tests/upgrade-test.sh
	shellcheck -S warning -e SC1091,SC2034 tests/restart-test.sh
release-test:
	bash tests/release-test.sh
check: lint test release-test
# .deb from the current index (local testing); a release's .deb is built by the release workflow from its tarball
deb:
	tools/release.sh 0.0.0-local --from-index --skip-checks --out dist && tools/build-deb.sh 0.0.0-local --dist dist
# install/upgrade/remove/purge with dpkg: root only, in a throwaway container (CI: .github/workflows/package.yml)
deb-test:
	bash tests/deb-test.sh
e2e:
	tests/e2e.sh
install:
	./install.sh
uninstall:
	./install.sh --uninstall
