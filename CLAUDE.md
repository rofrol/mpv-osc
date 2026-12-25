# mpv-osc

- Test: `luajit tests/test.lua`, from the repository root.
- Work is tracked in the issues of the local Forgejo, at
  http://127.0.0.1:3300/rofrol/mpv-osc/issues: file or find the issue before the
  work, and record the result there.
- The queue is that Forgejo's project `Task queue`; its command is `rr2 issue`
  and `rr2` runs the items of `Next`. The check of a run is `.rr2/check` in
  `~/personal_projects/mpv-osc-queue`.
- The repository is kept in sync on both remotes: `origin` is Forgejo (a local
  hook pushes `main` there as it moves), `github` is
  https://github.com/rofrol/mpv-osc.
