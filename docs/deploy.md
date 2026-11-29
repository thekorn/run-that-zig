# Deploy

`rtz deploy [file] <env> [command]` deploys from git with the ecosystem
file's `deploy.<env>` section, as pm2 does: `setup` clones `repo` into
`path/source` and links `path/current`, a plain `rtz deploy <env>` (or
`update`, or `ref <ref>`) fetches, resets to `ref`, records the commit in
`path/.deploys` and runs `post-deploy` (by default
`rtz startOrRestart <file> --env <env>`), and `revert [n]`, `curr`, `prev`,
`list` and `exec <cmd>` work as in pm2. The keys are pm2's: `user`, `host`
(one or a list, deployed in turn), `port`, `key`, `ssh_options`,
`forward-agent`, `needs_tty`, `fetch: "fast"`, `env` (exported for
`post-deploy`) and the `pre-setup`, `post-setup`, `pre-deploy-local`,
`pre-deploy` and `post-deploy` hooks. Without `--force`, a deploy refuses
uncommitted or unpushed local changes. pm2 runs visionmedia/deploy's shell
script; rtz runs the same commands itself, over `ssh`, or through local
`bash` when the host is `localhost`, and logs them to
`/tmp/rtz-deploy-$USER.log`. Hosts need `bash` and `git`, and `rtz` on their
PATH for the default `post-deploy`.
