**Updates**
- New: test guests first. Tag a guest `patchpilot-test`: it gets its OS updates first, and the other guests with the
  same OS release install a package version once it has run there for `TEST_DAYS` (3) and the guest is still healthy.
  A crash loop or a leak that the second check (`SECOND_CHECK=1`) finds there counts too. Security updates don't wait
  (`TEST_SECURITY=1`: they do). `status`, the reports and the guests' Notes say what waits, `doctor` shows which guest
  waits for which, `guests --no-wait` doesn't wait. For apt and dnf guests.
- New: `pve-patchpilot quarantine add ID PACKAGE` holds a package back on all guests when you, not a check, found out
  that it is broken.
