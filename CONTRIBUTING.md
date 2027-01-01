# Contributing

- `make check` (shellcheck + offline unit tests) must pass; CI runs it on every push.
- Every behaviour change needs a test in `tests/unit/`. `bash tests/run.sh` runs them all, `bash tests/run.sh held` one file. Put parsing and decisions in pure functions (input on stdin or
  arguments, output on stdout) so they can be tested without a PVE host; PVE commands are stubbed in `tests/stubs/`.
- A recipe for an app is one file in `lib/pve-patchpilot/recipes/`; the fields are explained at the top of `recipes.py`. Only
  what reads, never what changes something. Say in the pull request on which version you ran it, and how the app was installed.
- A change that users notice gets a file in `changelog.d/`, for example `changelog.d/host-checks.md`: a group in bold and one
  or more entries, in words a user understands. Don't edit `CHANGELOG.md` itself: the release puts the files together there,
  so that branches don't conflict. `tools/changelog.py show` prints the result; its `--help` text shows the format.
- Anything that changes guests must keep the safety model ([docs/safety-model.md](docs/safety-model.md)) true, and update it
  if it changes. Destructive actions log the exact command that undoes them.
- Changes to the update, snapshot or rollback paths: also run `tests/e2e.sh` on a PVE node (throwaway containers only; it
  cleans up after itself, `--keep` leaves them for debugging). Never test on guests you care about.
- Bug reports: include the output of `pve-patchpilot doctor --report` (versions, storage types, guest OS families; no
  names or addresses) and the `journalctl -t pve-patchpilot-guests` lines of the run (remove anything private).
- Ran it on a setup [docs/compatibility.md](docs/compatibility.md) marks as untested? The "Works (or not) on my setup"
  issue template takes a short report.
