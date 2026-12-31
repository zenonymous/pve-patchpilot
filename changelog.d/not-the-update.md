**Fewer needless rollbacks**
- A program that was started by hand (in a shell, tmux, or a service that is not enabled) no longer causes a rollback
  when the update needed a restart of the guest. The rollback could not bring it back either. A notice says to start it.
- A Docker container that finishes its work while the update runs (exit code 0, no restart policy) is no longer missed.
