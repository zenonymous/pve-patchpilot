**Updates**
- Fixed: a program that a command in a container left running (a Podman container started by a hook or an app update,
  for example) could keep pve-patchpilot's lock: every later run waited for it and then gave up.
