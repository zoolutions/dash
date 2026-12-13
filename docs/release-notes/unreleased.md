# dash (unreleased)

Notes for the next release.

## Fixes

- **`workers: master: auto` and `master: child` signal the app server's master, not
  the oldest child of a supervisor PID 1** (#241). A supervisor at PID 1 (`thrust`,
  `thruster`, `tini`, `dumb-init`, `docker-init`) adopts every orphan in the
  container, so its oldest child was often an agent the boot script left behind or
  an exited child it never reaped. dash refused to signal it, and `dash scale workers`
  and the autoscaler's worker ladder fell back to re-booting the host. Now the
  candidates are the children of every supervisor reached from PID 1 (`master: child`:
  the children of PID 1). Zombies, processes with an empty command line and processes
  with no handler for the signal are skipped. Of the rest, in the order the old walk
  met them (each supervisor's children by PID, a supervisor child's own children in
  its place), the first that is the parent of a `workers/process_pattern` process
  wins, else the first.
  When none qualifies, the warning names each candidate and why it was skipped.
- `dash doctor`'s Thruster check reads the names from PID 1 down to that same
  master, so it now names the app server under Thruster too (`docker-init > thrust > puma`).

## Compatibility

- `master: pid1` is unchanged.
- For `auto` and `child`, a tree where 4.5.0 signalled a process still has that
  process signalled, with one exception: an older child that catches the signal sits
  ahead of a different process that is the parent of the workers. 4.5.0 signalled the
  older one, which is not the master (and which a stop-by-default signal such as TTOU
  can stop); this release signals the workers' parent instead.
- Every tree where 4.5.0 refused now signals, unless no candidate qualifies.
- There are no config changes and no deprecations.
