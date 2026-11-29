# Watch mode

`watch: true` watches the app's `cwd` recursively; `watch` can also be a path
or a list of paths. Changes restart the app after `watch_delay` (milliseconds
in config files, seconds or `Nms` with `--watch-delay`). As in pm2:

- Without `ignore_watch`, dotfiles and `node_modules` are ignored. With it,
  only its patterns are: a name like `logs` matches any path segment, and a
  glob like `build/*.o` or `**/*.tmp` matches the path relative to `cwd`.
- `--ext js,json` restarts only on changes to files with those extensions.
  pm2 implements it by ignoring the other files that exist at start; rtz
  checks each change, so new files are filtered too.
- A plain `rtz stop` keeps watching, so the next change starts the app again.
  `rtz stop --watch` stops watching; `rtz restart --watch` starts it.

Unlike pm2, the app's own log and pid files never trigger a restart, even
when they sit inside the watched directory. It uses inotify on Linux and
kqueue on macOS, where every watched file and directory holds a descriptor.
