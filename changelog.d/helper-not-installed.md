**Community scripts**
- Fixed: a community script that installs nothing on purpose counted as a failed update, so the guest was rolled back
  with its OS updates, every night again. That happened when the project holds a new version back or has switched the
  app off, or when the container runs an older Debian than the script wants. The guest is left alone now, and a notice
  repeats the script's reason.
- Fixed: the same rollback when the script itself could not be downloaded.
- Fixed: `HELPER_COOLDOWN_DAYS` set for one guest was ignored when another guest's app was updated first in the same
  run: the scripts of that guest's delay were used for both.
