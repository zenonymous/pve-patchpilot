**Updates**
- Fixed: a guest or host that couldn't reach its package servers was reported as up to date. It is now tried again, and
  if that fails too, the report says that updates may be missing, and why. The same for broken package dependencies and
  for guests in which no command can be run.
