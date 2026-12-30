**Guest updates**
- New: `PRE_UPDATE` and `POST_UPDATE` per guest, commands that run inside the guest before and after an update, for
  example a database dump first. If the first one fails, nothing is updated; the second also runs after a failure or a
  rollback.
