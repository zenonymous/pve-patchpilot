**Security**
- New: a warning when a Debian or Ubuntu guest, or the host, has no security repository for its release (or one for
  another release, or one that was never downloaded). Such a system looks up to date but gets no security fixes.
  `SECURITY_REPO_CHECK=0` turns it off, also per guest.
