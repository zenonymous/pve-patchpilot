**Community scripts**
- Fixed: with `HELPER_SOURCE=upstream` an app update ended the guest's part of the run half-way (since 0.1.0). The app
  was not updated, and the health check, the rollback and the guest's line in the report were missing. The default
  (`cooldown`) was not affected.

**Reports**
- If a guest's part of the run ever breaks off half-way, the report says so and names the snapshot to go back to. Until
  now the guest was missing from the report without a word.
