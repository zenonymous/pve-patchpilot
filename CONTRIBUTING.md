# Contributing

- `make check` (shellcheck + offline unit tests) must pass; CI runs it on every push.
- Every behaviour change needs a test in `tests/run.sh`. Put parsing and decisions in pure functions (input on stdin or
  arguments, output on stdout) so they can be tested without a PVE host; PVE commands are stubbed in `tests/stubs/`.
- Anything that changes guests must keep the safety model ([docs/safety-model.md](docs/safety-model.md)) true, and update it
  if it changes. Destructive actions log the exact command that undoes them.
- Changes to the update, snapshot or rollback paths: also run `tests/e2e.sh` on a PVE node (throwaway containers only; it
  cleans up after itself, `--keep` leaves them for debugging). Never test on guests you care about.
- Bug reports: include `pveversion -v`, the storage type, the guest OS, and the `journalctl -t pve-patchpilot-guests` lines
  of the run (remove anything private).
