#!/usr/bin/env bash
# End-to-end tests: drive the rtz binary against a real daemon in a
# throwaway RTZ_HOME. Usage: tests/e2e.sh path/to/rtz   (or `zig build e2e`)
set -u
RTZ=$(realpath "${1:-zig-out/bin/rtz}")
export RTZ_HOME=$(mktemp -d /tmp/rtz-e2e.XXXXXX)
# Resolved, because rtz sees the cwd as getcwd() does (/private/tmp on macOS).
WORK=$(realpath "$(mktemp -d /tmp/rtz-e2e-apps.XXXXXX)")
cd "$WORK"
failures=0
trap '"$RTZ" kill >/dev/null 2>&1; rm -rf "$RTZ_HOME" "$WORK"' EXIT

rtz() { "$RTZ" "$@"; }
field() { rtz jlist | jq -r "$1"; }
pass() { echo "ok   - $1"; }
fail() { echo "FAIL - $1"; failures=$((failures + 1)); }
check() { # check <description> <expected> <command...>
  local desc=$1 want=$2; shift 2
  local got; got=$("$@" 2>&1)
  if [[ "$got" == "$want" ]]; then pass "$desc"; else fail "$desc (want '$want', got '$got')"; fi
}
# Polls a jq expression on jlist until it prints the expected value.
wait_for() { # wait_for <description> <jq expr> <expected> [seconds]
  local desc=$1 expr=$2 want=$3 secs=${4:-10} got=""
  for _ in $(seq $((secs * 10))); do
    got=$(field "$expr" 2>/dev/null)
    [[ "$got" == "$want" ]] && { pass "$desc"; return; }
    sleep 0.1
  done
  fail "$desc (want '$want', got '$got')"
}

cat > crash.sh <<'EOF'
#!/bin/sh
echo "run $pm_id"
exit 3
EOF
cat > stubborn.sh <<'EOF'
#!/bin/bash
trap 'echo "got SIGINT, ignoring"' INT
echo ready
while true; do sleep 0.1; done
EOF
cat > printer.sh <<'EOF'
#!/bin/bash
echo "hello from $name with $GREETING"
echo "to stderr" >&2
sleep 1000
EOF
chmod +x crash.sh stubborn.sh printer.sh

# --- daemon lifecycle ----------------------------------------------------
check "ping autostarts the daemon" "{ msg: 'pong' }" sh -c "\"$RTZ\" ping | tail -1"
[[ -S "$RTZ_HOME/rtz.sock" && -f "$RTZ_HOME/rtz.pid" ]] && pass "socket and pid file exist" || fail "socket and pid file exist"
check "empty list" "0" field 'length'

# --- crash loop: unstable restarts end in errored --------------------------
rtz start crash.sh --name crashy --max-restarts 3 --min-uptime 5000 >/dev/null
wait_for "crash loop stops as errored after max_restarts" '.[] | select(.name=="crashy") | .pm2_env.status' errored
check "restart counter counts automatic restarts" "2" field '.[] | select(.name=="crashy") | .pm2_env.restart_time'
check "exit code is recorded" "3" field '.[] | select(.name=="crashy") | .pm2_env.exit_code'
check "every run logged to the out file" "3" sh -c "grep -c '^run 0' \"$RTZ_HOME/logs/crashy-out.log\""

# --- manual restart of an errored app clears the crash counter -------------
rtz restart crashy >/dev/null
wait_for "manual restart re-runs an errored app" '.[] | select(.name=="crashy") | .pm2_env.status' errored
check "the manual restart granted a fresh crash budget" "6" sh -c "grep -c '^run 0' \"$RTZ_HOME/logs/crashy-out.log\""
rtz delete crashy >/dev/null

# --- autorestart false and stop_exit_codes ---------------------------------
rtz start crash.sh --name once --no-autorestart >/dev/null
wait_for "--no-autorestart leaves the app stopped" '.[] | select(.name=="once") | .pm2_env.status' stopped
check "--no-autorestart never restarts" "0" field '.[] | select(.name=="once") | .pm2_env.restart_time'
rtz start crash.sh --name codes --stop-exit-codes 3 >/dev/null
wait_for "a stop exit code leaves the app stopped" '.[] | select(.name=="codes") | .pm2_env.status' stopped
rtz delete once codes >/dev/null

# --- restart delay and exponential backoff ---------------------------------
rtz start crash.sh --name delayed --restart-delay 1500 >/dev/null
wait_for "restart_delay shows waiting restart" '.[] | select(.name=="delayed") | .pm2_env.status' "waiting restart" 3
sleep 0.5
check "no restart before the delay passes" "0" field '.[] | select(.name=="delayed") | .pm2_env.restart_time'
wait_for "restart happens after the delay" '.[] | select(.name=="delayed") | .pm2_env.restart_time' 1 3
rtz delete delayed >/dev/null
rtz start crash.sh --name backoff --exp-backoff-restart-delay 100 >/dev/null
wait_for "backoff grows the delay by 1.5x per crash" '.[] | select(.name=="backoff") | .pm2_env.prev_restart_delay >= 225' true 5
rtz delete backoff >/dev/null

# --- graceful stop, kill_timeout escalation ---------------------------------
rtz start stubborn.sh --kill-timeout 800 >/dev/null
wait_for "stubborn app online" '.[] | select(.name=="stubborn") | .pm2_env.status' online
pid=$(field '.[] | select(.name=="stubborn") | .pid')
start=$(date +%s%N)
rtz stop stubborn >/dev/null
elapsed=$(( ($(date +%s%N) - start) / 1000000 ))
check "stop returns once the app is stopped" "stopped" field '.[] | select(.name=="stubborn") | .pm2_env.status'
(( elapsed >= 700 && elapsed < 3000 )) && pass "SIGKILL after kill_timeout (${elapsed}ms)" || fail "SIGKILL after kill_timeout (${elapsed}ms)"
kill -0 "$pid" 2>/dev/null && fail "process is gone after stop" || pass "process is gone after stop"
check "the app saw SIGINT first" "1" sh -c "grep -c 'got SIGINT' \"$RTZ_HOME/logs/stubborn-out.log\""
check "pid file removed on exit" "no" sh -c "ls \"$RTZ_HOME/pids/stubborn-\"*.pid >/dev/null 2>&1 && echo yes || echo no"
rtz delete stubborn >/dev/null

# --- start by name, already launched, restart counter ---------------------
rtz start printer.sh --name web >/dev/null
wait_for "printer online" '.[] | select(.name=="web") | .pm2_env.status' online
check "starting the same script again is refused" "[RTZ][ERROR] Script already launched, add -f option to force re-execution" sh -c "\"$RTZ\" start printer.sh --name web 2>&1 >/dev/null"
old=$(field '.[] | select(.name=="web") | .pid')
rtz start web >/dev/null
wait_for "start <name> restarts it" '.[] | select(.name=="web") | .pm2_env.restart_time' 1
[[ "$(field '.[] | select(.name=="web") | .pid')" != "$old" ]] && pass "restart gives a new pid" || fail "restart gives a new pid"
check "pid file holds the pid" "$(field '.[] | select(.name=="web") | .pid')" cat "$RTZ_HOME/pids/web-$(field '.[] | select(.name=="web") | .pm_id').pid"
rtz stop web >/dev/null
check "start on a stopped app restarts it" "online" sh -c "\"$RTZ\" start printer.sh --name web >/dev/null; \"$RTZ\" jlist | jq -r '.[] | select(.name==\"web\") | .pm2_env.status'"
check "unknown targets are reported" "[RTZ][ERROR] Process or Namespace nope not found" sh -c "\"$RTZ\" stop nope 2>&1 >/dev/null"
rtz delete all >/dev/null
check "delete all empties the list" "0" field 'length'

# --- watch mode ---------------------------------------------------------------
mkdir -p w/ignored && cp printer.sh w/app.sh
restarts() { field '.[] | select(.name=="watched") | .pm2_env.restart_time'; }
rtz start app.sh --name watched --cwd w --watch --ignore-watch "ignored,*.tmp" -o w/out.log >/dev/null
wait_for "watched app online" '.[] | select(.name=="watched") | .pm2_env.status' online
check "jlist reports watching" "true" field '.[] | select(.name=="watched") | .pm2_env.watching'
check "ls shows watching enabled" "1" sh -c "\"$RTZ\" ls | grep watched | grep -c enabled"
echo x > w/new.js
wait_for "a new file restarts the app" '.[] | select(.name=="watched") | .pm2_env.restart_time' 1 3
sleep 1
check "its own log file inside cwd does not loop" "1" restarts
echo x > w/ignored/a.js; echo x > w/scratch.tmp
sleep 0.8
check "ignore_watch paths do not restart" "1" restarts
mkdir -p w/sub/deeper; sleep 0.5; restarted=$(restarts)
sleep 0.5; echo x > w/sub/deeper/b.js
wait_for "files in new subdirectories are watched" '.[] | select(.name=="watched") | .pm2_env.restart_time' $((restarted + 1)) 3
rtz stop watched >/dev/null
echo x >> w/new.js
wait_for "a plain stop keeps watching, so a change starts it (pm2)" '.[] | select(.name=="watched") | .pm2_env.status' online 3
rtz stop watched --watch >/dev/null
check "stop --watch stops watching" "false" field '.[] | select(.name=="watched") | .pm2_env.watching'
echo x >> w/new.js; sleep 0.8
check "an unwatched stopped app stays stopped" "stopped" field '.[] | select(.name=="watched") | .pm2_env.status'
rtz restart watched --watch >/dev/null
check "restart --watch starts watching" "true" field '.[] | select(.name=="watched") | .pm2_env.watching'
rtz delete watched >/dev/null
rtz start app.sh --name slow --cwd w --watch --watch-delay 1 -o /dev/null >/dev/null
wait_for "slow app online" '.[] | select(.name=="slow") | .pm2_env.status' online
echo x >> w/new.js; sleep 0.5
check "no restart before watch_delay" "0" field '.[] | select(.name=="slow") | .pm2_env.restart_time'
wait_for "restart after watch_delay" '.[] | select(.name=="slow") | .pm2_env.restart_time' 1 3
rtz delete slow >/dev/null

# --- cron_restart --------------------------------------------------------------
rtz start "sleep 1000" --name cron -c "*/2 * * * * *" >/dev/null
wait_for "cron_restart restarts the app on schedule" '.[] | select(.name=="cron") | .pm2_env.restart_time > 0' true 5
check "stop warns that the cron is still up" "[RTZ][WARN] App cron stopped but CRON RESTART is still UP */2 * * * * *" sh -c "\"$RTZ\" stop cron 2>&1 >/dev/null"
wait_for "the cron starts a stopped app again" '.[] | select(.name=="cron") | .pm2_env.status' online 5
rtz delete cron >/dev/null
check "a bad cron pattern is refused" "[RTZ][ERROR] Cron pattern error: invalid field in '61 * * * *'" sh -c "\"$RTZ\" start 'sleep 5' --name badcron --cron '61 * * * *' 2>&1 >/dev/null"

# --- send / attach: stdin of fork-mode apps -----------------------------------
cat > reader.sh <<'SH'
#!/bin/sh
while read -r l; do echo "got: $l"; done
SH
chmod +x reader.sh
rtz start ./reader.sh --name reader >/dev/null
reader=$(field '.[] | select(.name=="reader") | .pm_id')
rtz send "$reader" "hello stdin" >/dev/null
wait_for_log() { for _ in $(seq 30); do grep -q "$1" "$RTZ_HOME/logs/reader-out.log" 2>/dev/null && break; sleep 0.1; done; }
wait_for_log "got: hello stdin"
check "send writes a line to the app's stdin" "got: hello stdin" sh -c "grep 'hello stdin' '$RTZ_HOME/logs/reader-out.log'"
out=$( (sleep 0.5; echo typed; sleep 0.5) | timeout 5 "$RTZ" attach "$reader" 2>&1)
check "attach sends typed lines and shows the output" "got: typed" echo "$out"
check "send to an unknown id fails as in pm2" "[RTZ][ERROR] Process with ID <999> unknown." sh -c "\"$RTZ\" send 999 x 2>&1 >/dev/null"
rtz stop reader >/dev/null
check "send to a stopped app fails" "[RTZ][ERROR] Process with ID <$reader> offline." sh -c "\"$RTZ\" send $reader x 2>&1 >/dev/null"
check "attach needs a pm_id" "[RTZ][ERROR] pm_id must be a process number (not a process name)" sh -c "\"$RTZ\" attach reader 2>&1 >/dev/null"
rtz delete reader >/dev/null

# --- ecosystem file: env_<name>, --only, namespace -------------------------
cat > ecosystem.json <<EOF
{ "apps": [
  { "name": "eco-a", "script": "./printer.sh", "namespace": "eco", "time": true,
    "env": { "GREETING": "dev" }, "env_production": { "GREETING": "prod" } },
  { "name": "eco-b", "script": "sleep", "args": "1000", "namespace": "eco",
    "out_file": "./custom/b.log" }
]}
EOF
rtz start ecosystem.json --env production --only eco-a >/dev/null 2>&1
wait_for "--only starts just the named app" 'map(.name) | join(",")' "eco-a"
sleep 0.3
check "env_production overrides env" "1" sh -c "grep -c 'hello from eco-a with prod' \"$RTZ_HOME/logs/eco-a-out.log\""
check "--time prefixes lines" "1" sh -c "grep -cE '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}: hello' \"$RTZ_HOME/logs/eco-a-out.log\""
rtz start ecosystem.json --env production >/dev/null 2>&1
wait_for "starting the file again adds the rest" 'map(.name) | sort | join(",")' "eco-a,eco-b"
check "relative out_file resolves against cwd" "$WORK/custom/b.log" field '.[] | select(.name=="eco-b") | .pm2_env.pm_out_log_path'
rtz stop eco >/dev/null
check "a namespace is a target" "stopped,stopped" field 'map(.pm2_env.status) | join(",")'

# --- cluster mode (needs node) -----------------------------------------------
if command -v node >/dev/null; then
cat > server.js <<'JS'
const http = require('http');
const delay = Number(process.env.READY_DELAY || 0);
http.createServer((req, res) => {
  // /block keeps this instance busy, so only another one can accept.
  if (req.url === '/block') for (const end = Date.now() + 1000; Date.now() < end; );
  res.end(`${process.env.NODE_APP_INSTANCE}:${process.pid}\n`);
})
  .listen(Number(process.env.APP_PORT || process.env.PORT), () => {
    console.log(`listening ${process.env.NODE_APP_INSTANCE}`);
    if (delay) setTimeout(() => process.send('ready'), delay);
  });
JS
web() { field "[.[] | select(.name==\"web2\") | $1 | tostring] | join(\",\")"; }
PORT=18631 rtz start server.js -i 2 --name web2 >/dev/null
wait_for "-i 2 starts two instances" '[.[] | select(.name=="web2") | .pm2_env.status] | join(",")' "online,online"
check "a Node script with instances runs in cluster mode" "cluster_mode,cluster_mode" web .pm2_env.exec_mode
check "each instance gets NODE_APP_INSTANCE" "0,1" web .pm2_env.NODE_APP_INSTANCE
for id in $(web .pm_id | tr , ' '); do
  for _ in $(seq 50); do grep -q listening "$RTZ_HOME/logs/web2-out-$id.log" 2>/dev/null && break; sleep 0.1; done
done
check "each instance logs to its own -<id> file" "2" sh -c "cat '$RTZ_HOME'/logs/web2-out-*.log | grep -c listening"
check "ls shows cluster mode" "2" sh -c "\"$RTZ\" ls | grep web2 | grep -c cluster"
# The kernel picks the instance that accepts, often the same one many times
# in a row, so keep one instance busy: the other must answer meanwhile.
responders=$( (curl -s localhost:18631/block & sleep 0.3; for _ in 1 2 3; do curl -s -m 2 localhost:18631; done; wait) | sort -u | wc -l)
(( responders == 2 )) && pass "both instances serve the shared port" || fail "both instances serve the shared port ($responders)"

old=$(web .pid)
rm -f reload.done
( fails=0; ok=0; end=$((SECONDS + 15))
  while [[ ! -e reload.done ]] && (( SECONDS < end )); do
    if curl -s -m 2 localhost:18631 >/dev/null; then ok=$((ok + 1)); else fails=$((fails + 1)); fi
  done; echo "$fails $ok" > reload.result ) &
sleep 0.3
rtz reload web2 >/dev/null
touch reload.done; wait
read -r fails ok < reload.result
# The daemon holds the declared port's socket, so replacing instances never
# closes it (whatever net.ipv4.tcp_migrate_req says).
(( fails == 0 && ok > 10 )) && pass "rolling reload drops no requests ($ok served)" || fail "rolling reload drops no requests ($fails failed, $ok served)"
new=$(web .pid); overlap=0
for p in ${old//,/ }; do [[ ",$new," == *",$p,"* ]] && overlap=1; done
(( overlap == 0 )) && pass "reload replaces every process" || fail "reload replaces every process ($old -> $new)"
check "reload counts one restart per instance" "1,1" web .pm2_env.restart_time
check "old processes are gone after reload" "" sh -c "for p in ${old//,/ }; do kill -0 \$p 2>/dev/null && echo \$p; done"

rtz scale web2 4 >/dev/null
wait_for "scale N adds instances" '[.[] | select(.name=="web2") | .pm2_env.status] | join(",")' "online,online,online,online"
check "new instances take the next numbers" "0,1,2,3" web .pm2_env.NODE_APP_INSTANCE
sleep 0.8
check "scaled instances share the port without crashing" "1,1,0,0" web .pm2_env.restart_time
rtz scale web2 -2 >/dev/null
check "scale -N removes the oldest instances, as pm2" "2,3" web .pm2_env.NODE_APP_INSTANCE
rtz scale web2 +1 >/dev/null
check "scale +N reuses the lowest free number" "2,3,0" web .pm2_env.NODE_APP_INSTANCE
check "scale to the current count is refused" "[RTZ][ERROR] Nothing to do" sh -c "\"$RTZ\" scale web2 3 2>&1 >/dev/null"
rtz delete web2 >/dev/null
check "deleting the app frees its port" "000" sh -c "curl -s -o /dev/null -w '%{http_code}' -m 2 localhost:18631"

# A port the app does not declare falls back to SO_REUSEPORT, which Node
# supports only on Linux (macOS listen() fails with ENOTSUP).
if [[ $(uname) == Linux ]]; then
  APP_PORT=18634 rtz start server.js -i 2 --name undeclared >/dev/null
  wait_for "an undeclared port still starts every instance" '[.[] | select(.name=="undeclared") | .pm2_env.status] | join(",")' "online,online"
  sleep 1
  responders=$(for _ in $(seq 40); do curl -s localhost:18634; done | sort -u | wc -l)
  (( responders == 2 )) && pass "undeclared ports are shared with SO_REUSEPORT" || fail "undeclared ports are shared with SO_REUSEPORT ($responders)"
  check "the fallback instances do not crash" "0,0" field '[.[] | select(.name=="undeclared") | .pm2_env.restart_time | tostring] | join(",")'
  rtz delete undeclared >/dev/null
else
  echo "skip - undeclared ports use SO_REUSEPORT, which needs Linux"
fi

READY_DELAY=1000 PORT=18632 rtz start server.js -i 1 --name ready --wait-ready >/dev/null
wait_for "wait_ready app online" '.[] | select(.name=="ready") | .pm2_env.status' online
sleep 1.2
start=$(date +%s%N); rtz reload ready >/dev/null; elapsed=$(( ($(date +%s%N) - start) / 1000000 ))
(( elapsed >= 900 && elapsed < 2900 )) && pass "--wait-ready reload waits for process.send('ready') (${elapsed}ms)" || fail "--wait-ready reload waits for process.send('ready') (${elapsed}ms)"
rtz delete ready >/dev/null
PORT=18633 rtz start server.js -i 1 --name silent --wait-ready --listen-timeout 400 >/dev/null
wait_for "silent app online" '.[] | select(.name=="silent") | .pm2_env.status' online
start=$(date +%s%N); rtz reload silent >/dev/null; elapsed=$(( ($(date +%s%N) - start) / 1000000 ))
(( elapsed >= 350 && elapsed < 2000 )) && pass "reload goes on after listen_timeout (${elapsed}ms)" || fail "reload goes on after listen_timeout (${elapsed}ms)"
check "the replacement stays online" "online 1" field '.[] | select(.name=="silent") | "\(.pm2_env.status) \(.pm2_env.restart_time)"'
rtz delete silent >/dev/null
else
  echo "skip - cluster mode tests need node"
fi

rtz start printer.sh -i 2 --name multi >/dev/null
wait_for "a non-Node script with -i runs N fork instances" '[.[] | select(.name=="multi") | .pm2_env.exec_mode] | join(",")' "fork_mode,fork_mode"
rtz restart multi >/dev/null
check "restart of fork instances restarts each" "1,1" field '[.[] | select(.name=="multi") | .pm2_env.restart_time | tostring] | join(",")'
rtz delete multi >/dev/null

# --- YAML ecosystem file ----------------------------------------------------
rtz delete all >/dev/null
cat > ecosystem.yml <<'YAML'
# pm2-style YAML config
apps:
  - name: yaml-a          # comment after a value
    script: ./printer.sh
    namespace: yaml
    env:
      GREETING: from yaml
    env_production:
      GREETING: "yaml prod"
  - name: yaml-b
    script: sleep
    args: [1000]
    namespace: yaml
    autorestart: false
    kill_timeout: 500
YAML
rtz start ecosystem.yml --env production >/dev/null 2>&1
wait_for "a YAML ecosystem starts every app" 'map(select(.pm2_env.namespace=="yaml") | .pm2_env.status) | join(",")' "online,online"
sleep 0.3
check "YAML env_production applies" "1" sh -c "grep -c 'hello from yaml-a with yaml prod' \"$RTZ_HOME/logs/yaml-a-out.log\""
check "YAML scalars keep their types" "false 500" field '.[] | select(.name=="yaml-b") | "\(.pm2_env.autorestart) \(.pm2_env.kill_timeout)"'
rtz delete ecosystem.yml >/dev/null
check "delete with a YAML file removes its apps" "0" field 'length'
mkdir -p nested/app
printf 'apps:\n  - name: nested\n    script: sleep\n    args: [1000]\n    cwd: app\n' > nested/ecosystem.yml
rtz start nested/ecosystem.yml >/dev/null 2>&1
check "a relative cwd resolves against the file's folder" "$WORK/nested/app" field '.[] | select(.name=="nested") | .pm2_env.pm_cwd'
rtz delete nested >/dev/null
printf 'apps:\n  - name: bad\n   script: x\n' > broken.yaml
check "malformed YAML names the line" "1" sh -c "\"$RTZ\" start broken.yaml 2>&1 | grep -c 'line 3: bad indentation'"
rtz start ecosystem.json --env production >/dev/null 2>&1
wait_for "ecosystem.json apps back for the next tests" 'map(.name) | sort | join(",")' "eco-a,eco-b"

# --- save / resurrect, kill stops apps -------------------------------------
rtz start eco >/dev/null
rtz save >/dev/null
check "dump lists both apps" "eco-a,eco-b" sh -c "jq -r 'map(.name) | sort | join(\",\")' \"$RTZ_HOME/dump.rtz\""
apppid=$(field '.[] | select(.name=="eco-b") | .pid')
rtz kill >/dev/null
kill -0 "$apppid" 2>/dev/null && fail "kill stops the apps" || pass "kill stops the apps"
[[ ! -e "$RTZ_HOME/rtz.sock" && ! -e "$RTZ_HOME/rtz.pid" ]] && pass "kill removes socket and pid file" || fail "kill removes socket and pid file"
rtz resurrect >/dev/null
wait_for "resurrect brings both back online" 'map(.pm2_env.status) | join(",")' "online,online"
check "resurrect keeps the env" "prod" field '.[] | select(.name=="eco-a") | .pm2_env.env.GREETING'

# --- id, env, update, startOrRestart, cleardump ----------------------------
eco_a=$(field '.[] | select(.name=="eco-a") | .pm_id')
check "id prints the pm_ids like pm2" "[ $eco_a ]" rtz id eco-a
check "id of an unknown app is empty" "[]" rtz id nope
check "env prints the app's variables" "GREETING: prod" sh -c "\"$RTZ\" env $eco_a | grep '^GREETING:'"
check "env of an unknown id fails" "[RTZ][ERROR] Modules with id 999 not found" sh -c "\"$RTZ\" env 999 2>&1 >/dev/null"
old_daemon=$(cat "$RTZ_HOME/rtz.pid")
rtz update >/dev/null 2>&1
[[ "$(cat "$RTZ_HOME/rtz.pid")" != "$old_daemon" ]] && pass "update starts a new daemon" || fail "update starts a new daemon"
wait_for "update brings the apps back" 'map(.pm2_env.status) | join(",")' "online,online"
rtz delete eco-b >/dev/null
before=$(field '.[] | select(.name=="eco-a") | .pm2_env.restart_time')
rtz startOrRestart ecosystem.json --env production >/dev/null 2>&1
wait_for "startOrRestart starts missing apps" 'map(.name) | sort | join(",")' "eco-a,eco-b"
check "startOrRestart restarts running ones" "$((before + 1))" field '.[] | select(.name=="eco-a") | .pm2_env.restart_time'
rtz cleardump >/dev/null
check "cleardump empties the dump" "[]" cat "$RTZ_HOME/dump.rtz"
rtz save >/dev/null

# --- logs streaming ----------------------------------------------------------
rtz logs eco-a --raw --lines 0 > stream.txt 2>&1 &
logs_pid=$!
sleep 0.5
rtz restart eco-a >/dev/null
sleep 0.7
kill $logs_pid 2>/dev/null; wait $logs_pid 2>/dev/null
grep -q "hello from eco-a with prod" stream.txt && pass "logs streams new output" || fail "logs streams new output ($(cat stream.txt))"
grep -q "to stderr" stream.txt && pass "logs streams stderr too" || fail "logs streams stderr too"
rtz logs eco-a --json > json.txt 2>&1 &
json_pid=$!
rtz logs eco-a --format --out > format.txt 2>&1 &
format_pid=$!
sleep 0.5
rtz restart eco-a >/dev/null
sleep 0.7
kill $json_pid $format_pid 2>/dev/null; wait $json_pid $format_pid 2>/dev/null
check "logs --json prints pm2's log objects" "out eco-a true" sh -c "jq -r 'select(.message? and (.message | test(\"hello from eco-a\"))) | \"\\(.type) \\(.app_name) \\(.timestamp | test(\"Z$\"))\"' json.txt | head -1"
check "logs --json reports process events" "1" sh -c "jq -r 'select(.type==\"process_event\" and .status==\"online\" and .app_name==\"eco-a\") | .status' json.txt | wc -l | tr -d ' '"
check "logs --format prints key=value lines" "1" sh -c "grep -cE '^timestamp=[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9:]{8}[+-][0-9]{4} app=eco-a id=[0-9]+ type=out message=hello from eco-a' format.txt"
check "logs --format --out leaves out stderr" "0" sh -c "grep -c 'type=error' format.txt"
rtz logs eco-a --lines 0 --timestamp "HH:mm [ts]" > ts.txt 2>&1 &
ts_pid=$!
env -u NO_COLOR FORCE_COLOR=1 "$RTZ" logs eco-a --lines 0 --highlight eco-a > hl.txt 2>&1 &
hl_pid=$!
sleep 0.5
rtz restart eco-a >/dev/null
sleep 0.7
kill $ts_pid $hl_pid 2>/dev/null; wait $ts_pid $hl_pid 2>/dev/null
check "logs --timestamp <format> stamps streamed lines" "1" sh -c "grep -cE '^[0-9]{2}:[0-9]{2} ts [0-9]+\\|eco-a +\\| hello from eco-a' ts.txt"
check "logs --highlight marks the first match" "1" sh -c "grep -c \"hello from \$(printf '\\033')\\[100meco-a\$(printf '\\033')\\[49m\" hl.txt"
rtz flush eco-a >/dev/null
check "flush empties the log files" "0" sh -c "cat \"$RTZ_HOME/logs/eco-a-out.log\" \"$RTZ_HOME/logs/eco-a-error.log\" | wc -c"

# --- colors, as pm2 prints them ----------------------------------------------
check "ls has no colors when NO_COLOR is set" "0" sh -c "NO_COLOR=1 \"$RTZ\" ls | grep -c \$(printf '\\033')"
check "ls colors an online status green bold" "yes" sh -c "env -u NO_COLOR FORCE_COLOR=1 \"$RTZ\" ls | grep -q \"\$(printf '\\033')\\[1m\$(printf '\\033')\\[32monline\" && echo yes"
check "colors do not change the table layout" "$("$RTZ" ls | head -3)" sh -c "env -u NO_COLOR FORCE_COLOR=1 \"$RTZ\" ls | sed 's/\\x1b\\[[0-9;]*m//g' | head -3"
rtz restart eco-a >/dev/null
for _ in $(seq 30); do [[ -s "$RTZ_HOME/logs/eco-a-out.log" ]] && break; sleep 0.1; done
check "error prefixes are red" "yes" sh -c "env -u NO_COLOR FORCE_COLOR=1 \"$RTZ\" env 999 2>&1 | grep -q \"^\$(printf '\\033')\\[31m\\[RTZ\\]\\[ERROR\\] \$(printf '\\033')\\[39mModules with id 999\" && echo yes"
check "describe styles its keys like pm2" "yes" sh -c "env -u NO_COLOR FORCE_COLOR=1 \"$RTZ\" describe eco-a | grep -q \"\$(printf '\\033')\\[1m\$(printf '\\033')\\[36mexec cwd\" && echo yes"
check "logs prefixes stdout green" "yes" sh -c "env -u NO_COLOR FORCE_COLOR=1 \"$RTZ\" logs eco-a --nostream --lines 1 --out | grep -q \"\$(printf '\\033')\\[32m[0-9]*|eco-a\" && echo yes"

# --- monit dashboard ---------------------------------------------------------
check "monit needs a terminal" "[RTZ][ERROR] monit needs a terminal" sh -c "\"$RTZ\" monit </dev/null 2>&1 >/dev/null"
# util-linux script gives monit a pseudo-terminal; q quits.
if script -qfec true /dev/null >/dev/null 2>&1; then
  (sleep 1.5; printf q) | timeout 10 script -qfec "\"$RTZ\" monit" /dev/null > monit.txt 2>&1
  check "monit exits on q" "0" echo "$?"
  check "monit draws pm2's boards" "yes" sh -c "grep -q 'Process List' monit.txt && grep -q 'eco-a' monit.txt && grep -q ' Metadata ' monit.txt && echo yes"
  check "monit restores the terminal" "yes" sh -c "tail -c 40 monit.txt | grep -q \"\$(printf '\\033')\\[?1049l\" && echo yes"
fi

# --- log rotation (built-in pm2-logrotate) ---------------------------------
cat > counter.sh <<'EOF'
#!/bin/bash
i=0; while true; do i=$((i + 1)); echo "$i padding padding padding"; sleep 0.005; done
EOF
chmod +x counter.sh
check "install writes the module defaults" "10M 30 false" sh -c "\"$RTZ\" install pm2-logrotate >/dev/null && jq -r '.\"pm2-logrotate\" | \"\(.max_size) \(.retain) \(.compress)\"' \"$RTZ_HOME/module_conf.json\""
check "get reads one setting" "[RTZ] Value for module pm2-logrotate key retain: 30" rtz get pm2-logrotate:retain
check "multiset sets every pair and shows the module" "1" sh -c "\"$RTZ\" multiset 'pm2-logrotate:max_size 2K pm2-logrotate:workerInterval 1 pm2-logrotate:retain all' | grep -c '^Module: pm2-logrotate'"
check "multiset stores the values" "2K 1 all" sh -c "jq -r '.\"pm2-logrotate\" | \"\\(.max_size) \\(.workerInterval) \\(.retain)\"' \"$RTZ_HOME/module_conf.json\""
check "multiset keeps quoted values together" "a b" sh -c "\"$RTZ\" multiset 'myapp:greeting \"a b\"' >/dev/null; jq -r '.myapp.greeting' \"$RTZ_HOME/module_conf.json\""
check "multiset needs pairs" "1" sh -c "\"$RTZ\" multiset 'myapp:x' 2>&1 | grep -c 'needs key value pairs'"
rtz unset myapp >/dev/null
rtz start counter.sh --name counter >/dev/null
rtz start counter.sh -i 2 --name pair >/dev/null
sleep 3.5
rtz stop counter pair >/dev/null
for id in $(field '[.[] | select(.name=="pair") | .pm_id | tostring] | join(" ")'); do
  ls "$RTZ_HOME/logs/pair-out-${id}__"*.log >/dev/null 2>&1 && pass "instance $id's -$id log is rotated under its own name" || fail "instance $id's -$id log is rotated under its own name ($(ls "$RTZ_HOME/logs" | grep pair | tr '\n' ' '))"
  cat "$RTZ_HOME/logs/pair-out-$id"*.log | cut -d' ' -f1 | sort -n | uniq > pair.txt
  check "instance $id's rotated logs keep every line once" "1 $(cat "$RTZ_HOME/logs/pair-out-$id"*.log | wc -l)" sh -c "echo \$(head -1 pair.txt) \$(tail -1 pair.txt)"
done
rtz delete pair >/dev/null
copies=$(ls "$RTZ_HOME"/logs/counter-out__*.log 2>/dev/null | wc -l)
(( copies >= 2 )) && pass "files over max_size are rotated each workerInterval" || fail "files over max_size are rotated each workerInterval ($copies copies)"
cat "$RTZ_HOME"/logs/counter-out*.log | cut -d' ' -f1 | sort -n > lines.txt
check "rotation loses and repeats no line" "1 $(wc -l < lines.txt)" sh -c "echo \$(head -1 lines.txt) \$(tail -1 lines.txt)"
check "lines are unique" "$(wc -l < lines.txt)" sh -c "uniq lines.txt | wc -l"
rtz set pm2-logrotate:max_size 100M >/dev/null
rtz set pm2-logrotate:compress true >/dev/null
rtz set pm2-logrotate:retain 2 >/dev/null
rtz set pm2-logrotate:dateFormat "YYYY-MM-DD_HH-mm-ss-SSS" >/dev/null
rtz set pm2-logrotate:rotateInterval "* * * * * *" >/dev/null
rtz restart counter >/dev/null
sleep 2.5
check "rotateInterval rotates into valid gzip files" "ok" sh -c "ls \"$RTZ_HOME\"/logs/counter-out__*.log.gz >/dev/null 2>&1 && gzip -t \"$RTZ_HOME\"/logs/counter-out__*.log.gz && echo ok"
check "retain keeps the newest copies" "2" sh -c "ls \"$RTZ_HOME\"/logs/ | grep -c '^counter-out__'"
rtz uninstall pm2-logrotate >/dev/null
sleep 1.2
before=$(ls "$RTZ_HOME"/logs | wc -l); sleep 2; after=$(ls "$RTZ_HOME"/logs | wc -l)
check "uninstall stops rotating" "$before" echo "$after"
rtz delete counter >/dev/null
# --- startup scripts (without root) ------------------------------------------
if [[ $(id -u) != 0 ]]; then
  out=$(rtz startup systemd -u alice --hp /home/alice 2>&1); code=$?
  [[ $code == 1 && "$out" == *"sudo env PATH=\$PATH:$(dirname "$RTZ") $RTZ startup systemd -u alice --hp /home/alice"* ]] \
    && pass "startup without root prints the sudo command" || fail "startup without root prints the sudo command ($code: $out)"
fi
check "unsupported init systems are named" "1" sh -c "\"$RTZ\" startup smf 2>&1 | grep -c 'smf is not supported'"
check "resurrect without a dump still succeeds, as pm2" "0 1" sh -c "out=\$(RTZ_HOME=\"$RTZ_HOME/nodump\" \"$RTZ\" resurrect 2>&1); echo \$? \$(echo \"\$out\" | grep -c 'No processes saved'); RTZ_HOME=\"$RTZ_HOME/nodump\" \"$RTZ\" kill >/dev/null"

# --- start options ---------------------------------------------------------
cat > envy.sh <<'EOF'
#!/bin/sh
echo "FOO=$FOO SECRET_TOKEN=${SECRET_TOKEN-unset}"
sleep 1000
EOF
cat > tree.sh <<'EOF'
#!/bin/sh
sleep 4242 &
echo started
wait
EOF
cat > ticker.sh <<'EOF'
#!/bin/sh
while true; do echo tick; sleep 0.2; done
EOF
chmod +x envy.sh tree.sh ticker.sh
envval() { field ".[] | select(.name==\"$1\") | .pm2_env.env.$2 // \"unset\""; }
wait_log() { for _ in $(seq 30); do grep -q "$2" "$1" 2>/dev/null && return; sleep 0.1; done; }
FOO=1 rtz start envy.sh --name envy >/dev/null
check "restart without --update-env says how to update the env" "Use --update-env to update environment variables" sh -c "FOO=2 \"$RTZ\" restart envy | head -1"
check "restart without --update-env keeps the env" "1" envval envy FOO
FOO=3 rtz restart envy --update-env >/dev/null
check "restart --update-env applies the shell's env" "3" envval envy FOO
wait_log "$RTZ_HOME/logs/envy-out.log" "FOO=3"
check "the restarted app sees the new env" "1" grep -c "FOO=3" "$RTZ_HOME/logs/envy-out.log"
FOO=4 SECRET_TOKEN=t rtz restart envy -a --filter-env TOKEN >/dev/null
check "-a with --filter-env drops keys on update" "4 unset" sh -c "echo \$(\"$RTZ\" jlist | jq -r '.[] | select(.name==\"envy\") | .pm2_env.env | \"\\(.FOO) \\(.SECRET_TOKEN // \"unset\")\"')"
check "--env needs an ecosystem file" "[RTZ][ERROR] Using --env [env] without passing the ecosystem.config.js does not work" sh -c "\"$RTZ\" restart envy --env production 2>&1 >/dev/null"
SECRET_TOKEN=s FOO=1 rtz start envy.sh --name filtered --filter-env TOKEN >/dev/null
check "--filter-env <key> drops matching keys at start" "1 unset" sh -c "echo \$(\"$RTZ\" jlist | jq -r '.[] | select(.name==\"filtered\") | .pm2_env.env | \"\\(.FOO) \\(.SECRET_TOKEN // \"unset\")\"')"
SECRET_TOKEN=u rtz restart filtered -a >/dev/null
check "--update-env reuses the app's filter_env" "unset" envval filtered SECRET_TOKEN
FOO=1 rtz start envy.sh --name based --filter-env >/dev/null
check "--filter-env alone keeps only the base variables" "unset true" sh -c "echo \$(\"$RTZ\" jlist | jq -r '.[] | select(.name==\"based\") | .pm2_env.env | \"\\(.FOO // \"unset\") \\(has(\"PATH\"))\"')"
rtz start envy.sh --name later --no-autostart -k 500 >/dev/null
check "--no-autostart adds the app stopped" "stopped 0" sh -c "echo \$(\"$RTZ\" jlist | jq -r '.[] | select(.name==\"later\") | \"\\(.pm2_env.status) \\(.pid)\"')"
check "-k sets kill_timeout" "500" field '.[] | select(.name=="later") | .pm2_env.kill_timeout'
rtz start later >/dev/null
wait_for "a stopped app added with --no-autostart starts on start" '.[] | select(.name=="later") | .pm2_env.status' online
PM2_KILL_SIGNAL=SIGTERM rtz start tree.sh --name tree -o tree.log >/dev/null
wait_log tree.log started
rtz stop tree >/dev/null
check "stop kills the app's children (treekill)" "0" sh -c "pgrep -f 'sleep 424[2]' | wc -l | tr -d ' '"
rtz delete tree >/dev/null
rm -f tree.log
PM2_KILL_SIGNAL=SIGTERM rtz start tree.sh --name tree --no-treekill -o tree.log >/dev/null
wait_log tree.log started
rtz stop tree >/dev/null
check "--no-treekill only stops the main process" "1" sh -c "pgrep -f 'sleep 424[2]' | wc -l | tr -d ' '"
pkill -f 'sleep 424[2]'
rtz start envy.sh --name jsonlog --log-type json >/dev/null
wait_log "$RTZ_HOME/logs/jsonlog-out.log" FOO
check "--log-type json writes pm2's log objects" "jsonlog out true true" sh -c "jq -r '\"\\(.app_name) \\(.type) \\(.message | test(\"^FOO=\")) \\(.timestamp | test(\"Z$\"))\"' \"$RTZ_HOME/logs/jsonlog-out.log\""
mkdir -p extd
rtz start "$WORK/envy.sh" --name exty --cwd extd --watch --ext json -o /dev/null >/dev/null
wait_for "exty online" '.[] | select(.name=="exty") | .pm2_env.status' online
touch extd/a.js; sleep 1
check "--ext ignores other files" "0" field '.[] | select(.name=="exty") | .pm2_env.restart_time'
touch extd/b.json
wait_for "--ext restarts on matching files" '.[] | select(.name=="exty") | .pm2_env.restart_time' 1 3
rtz start envy.sh --name written -w >/dev/null
check "-w writes the config to <name>-pm2.json" "written" jq -r .name written-pm2.json
rtz start envy.sh --name noop --no-vizion --no-pmx --source-map-support --parallel 2 >/dev/null
wait_for "pm2's Node.js-only options are accepted" '.[] | select(.name=="noop") | .pm2_env.status' online
check "ls sorts by name by default" "$(field '[.[].name] | sort | .[0]')" sh -c "\"$RTZ\" ls | awk -F'│' 'NR==4 {gsub(/^ +| +$/, \"\", \$3); print \$3}'"
check "ls --sort id:desc" "$(field '[.[].pm_id] | max')" sh -c "\"$RTZ\" ls --sort id:desc | awk -F'│' 'NR==4 {gsub(/ /, \"\", \$2); print \$2}'"
check "ls -m prints a block per process" "$(field 'length')" sh -c "\"$RTZ\" ls -m | grep -c '^+--- '"
check "ls -m shows pm2's fields" "namespace : default" sh -c "\"$RTZ\" ls -m | grep -A1 '^+--- envy\$' | tail -1"
check "--no-color turns colors off" "0" sh -c "env -u NO_COLOR FORCE_COLOR=1 \"$RTZ\" ls --no-color | grep -c \$(printf '\\033')"
timeout 2 "$RTZ" start ticker.sh --name att --attach > att.txt 2>&1
check "--attach streams the started app's logs" "1 yes" sh -c "echo \$(grep -c 'Log streaming apps id: [0-9]' att.txt) \$(grep -qE '^[0-9]+\\|att \\| tick' att.txt && echo yes)"
ND="$RTZ_HOME/nd"
RTZ_HOME="$ND" timeout 3 "$RTZ" start "$WORK/ticker.sh" --name nd --no-daemon > nd.txt 2>&1
check "--no-daemon streams logs after the command" "1 yes" sh -c "echo \$(grep -c 'Continue to stream logs' nd.txt) \$(grep -qE '^[0-9:]{8} [0-9]+\\|nd \\| tick' nd.txt && echo yes)"
for _ in $(seq 50); do [[ -S "$ND/rtz.sock" ]] || break; sleep 0.1; done
[[ -S "$ND/rtz.sock" ]] && fail "the --no-daemon daemon exits with its client" || pass "the --no-daemon daemon exits with its client"
RTZ_HOME="$ND" "$RTZ" kill >/dev/null 2>&1
if [[ $(id -u) != 0 ]]; then
  check "--uid needs root" "[RTZ][ERROR] To use --uid and --gid please run rtz as root" sh -c "\"$RTZ\" start /bin/sleep --uid nobody -- 100 2>&1 >/dev/null"
fi
if [[ $(id -u) != 0 ]] && sudo -n true 2>/dev/null; then
  RH="$RTZ_HOME/root"
  sroot() { sudo -n env RTZ_HOME="$RH" "$RTZ" "$@"; }
  sroot start /bin/sleep --name asnobody --uid nobody --cwd / -- 1000 >/dev/null
  pid=$(sroot jlist | jq -r '.[] | select(.name=="asnobody") | .pid')
  check "--uid runs the app as that user and group" "nobody $(id -gn nobody)" sh -c "echo \$(ps -o user=,group= -p $pid)"
  check "--uid sets the user's HOME" "$(getent passwd nobody | cut -d: -f6)" sh -c "sudo -n env RTZ_HOME=\"$RH\" \"$RTZ\" jlist | jq -r '.[] | select(.name==\"asnobody\") | .pm2_env.env.HOME'"
  check "an unknown --uid fails" "[RTZ][ERROR] User no-such-user-xyz cannot be found" sh -c "sudo -n env RTZ_HOME=\"$RH\" \"$RTZ\" start /bin/sleep --uid no-such-user-xyz -- 1 2>&1 >/dev/null"
  sroot kill >/dev/null 2>&1
  sudo -n rm -rf "$RH"
fi
if command -v node >/dev/null; then
  cat > graceful.js <<'EOF'
process.on('SIGINT', () => console.log('ignored SIGINT'));
process.on('message', (m) => { if (m === 'shutdown') { console.log('got shutdown'); process.exit(0); } });
setInterval(() => {}, 1000);
console.log('up');
EOF
  stop_ms() { local t=$(date +%s%N); rtz stop "$1" >/dev/null; echo $(( ($(date +%s%N) - t) / 1000000 )); }
  rtz start graceful.js --name swm --shutdown-with-message -k 3000 -o swm.log >/dev/null
  rtz start graceful.js --name nomsg -k 1500 -o /dev/null >/dev/null
  rtz start graceful.js --name swmc -i 2 --shutdown-with-message -k 3000 -o swmc.log >/dev/null
  wait_log swm.log up; sleep 0.5
  ms=$(stop_ms swm)
  check "--shutdown-with-message stops a fork app with a message" "yes" sh -c "[ $ms -lt 1000 ] && grep -q 'got shutdown' swm.log && echo yes || echo '$ms ms'"
  ms=$(stop_ms nomsg)
  check "without it the app ignores kill_signal until SIGKILL" "yes" sh -c "[ $ms -ge 1500 ] && echo yes || echo '$ms ms'"
  rtz stop swmc >/dev/null
  check "cluster instances get the shutdown message" "2" sh -c "cat swmc-*.log | grep -c 'got shutdown'"
  for app in swm nomsg swmc; do rtz delete $app >/dev/null; done
fi
rtz start crash.sh --name swmsh --shutdown-with-message --no-autostart > swmsh.txt 2>&1
check "a non-Node app with --shutdown-with-message is warned about" "1" grep -c "shutdown_with_message needs a Node.js/Bun script" swmsh.txt
rtz delete swmsh >/dev/null
for app in envy filtered based later tree jsonlog exty written noop att; do rtz delete $app >/dev/null; done

# --- ecosystem / init ------------------------------------------------------
mkdir -p eco-gen
(cd eco-gen && PWD="$WORK/eco-gen" "$RTZ" init simple > ../init.txt 2>&1)
check "init simple writes pm2's simple template" "[RTZ] File $WORK/eco-gen/ecosystem.config.js generated|app1 ./app.js" sh -c "echo \"\$(cat init.txt)|\$(grep -o 'name   : \"app1\"' eco-gen/ecosystem.config.js | cut -d'\"' -f2) \$(grep -o '\"./app.js\"' eco-gen/ecosystem.config.js | tr -d '\"')\""
(cd eco-gen && PWD="$WORK/eco-gen" "$RTZ" ecosystem >/dev/null 2>&1)
check "ecosystem overwrites it with the full sample" "1" grep -c "rtz reload ecosystem.config.js --env production" eco-gen/ecosystem.config.js
if command -v node >/dev/null; then
  check "the sample loads as an ecosystem file" "index service-worker" sh -c "cd eco-gen && node -e \"console.log(require('./ecosystem.config.js').apps.map(a => a.script.replace(/^\\\\.\\\\/|\\\\/\$|\\\\.js\$/g, '')).join(' '))\""
fi
rm -rf eco-gen init.txt

# --- serve -------------------------------------------------------------------
mkdir -p site/sub
echo '<h1>home</h1>' > site/index.html; echo 'body{}' > site/style.css; echo nested > "site/sub/a b.txt"; echo hide > site/.dot
check "serve starts static-page-server-<port>" "[RTZ] Serving $WORK/site on port 18911" sh -c "\"$RTZ\" serve site 18911 | grep Serving"
check "serve answers with the homepage" "200 text/html <h1>home</h1>" sh -c "sleep 0.3; curl -s -o b.txt -w '%{http_code} %{content_type}' localhost:18911/; echo \" \$(cat b.txt)\""
check "serve sets pm2's content types" "text/css" curl -s -o /dev/null -w '%{content_type}' localhost:18911/style.css
check "serve decodes paths" "nested" curl -s "localhost:18911/sub/a%20b.txt"
check "serve answers 404" "404 404 Not Found" sh -c "echo \$(curl -s -w ' %{http_code}' localhost:18911/missing | awk '{print \$NF, \$1, \$2, \$3}')"
check "serve refuses paths outside the directory" "403" curl -s --path-as-is -o /dev/null -w '%{http_code}' localhost:18911/../../etc/passwd
check "serve rejects bad escapes" "400 400" sh -c "echo \$(curl -s -o /dev/null -w '%{http_code}' localhost:18911/%) \$(curl -s -o /dev/null -w '%{http_code}' localhost:18911/%00)"
rtz serve site --port 18912 --spa --name spa >/dev/null
rtz serve site 18913 --ftp >/dev/null
rtz serve site 18914 --basic-auth-username u --basic-auth-password p >/dev/null
sleep 0.3
check "--spa serves the homepage for unknown paths" "<h1>home</h1>" curl -s localhost:18912/app/route
check "--ftp lists directories without dotfiles" '<a href="../">../</a> <a href="a%20b.txt">a b.txt</a>' sh -c "echo \$(curl -s localhost:18913/sub/ | grep -o '<a href=\"[^\"]*\">[^<]*</a>')"
check "--ftp hides dotfiles" "0" sh -c "curl -s localhost:18913/ | grep -c '\\.dot'"
check "basic auth rejects missing and wrong credentials" "401 401" sh -c "echo \$(curl -s -o /dev/null -w '%{http_code}' localhost:18914/) \$(curl -s -u u:x -o /dev/null -w '%{http_code}' localhost:18914/)"
check "basic auth accepts the right ones" "<h1>home</h1>" curl -s -u u:p localhost:18914/
for app in static-page-server-18911 spa static-page-server-18913 static-page-server-18914; do rtz delete $app >/dev/null; done
check "deleting a server frees its port" "000" sh -c "curl -s -o /dev/null -w '%{http_code}' -m 2 localhost:18911/"
rm -rf site b.txt

# --- report / slist ---------------------------------------------------------
rtz report > report.txt 2>&1
check "report has pm2's sections" "RTZ report Daemon CLI System info RTZ list Daemon logs" sh -c "grep -oE '^--- [A-Za-z ]+ -' report.txt | sed -E 's/^--- | -\$//g' | paste -sd' ' -"
check "report shows the daemon's pid" "$(cat "$RTZ_HOME/rtz.pid")" sh -c "grep '^pid ' report.txt | awk '{print \$3}'"
check "report fences the report and tails the daemon log" "2 yes" sh -c "echo \$(grep -cxF '\`\`\`' report.txt) \$(grep -q '^RTZ        | ' report.txt && echo yes)"
rm -f report.txt
if [[ $(uname) == Linux ]]; then
  check "slist reports pm2's metrics" "CPU Usage RAM Total Disk Reads fs:use:/" sh -c "\"$RTZ\" slist | grep -oE \"^  '(CPU Usage|RAM Total|Disk Reads|fs:use:/)'\" | tr -d \"'\" | sed 's/^  //' | paste -sd' ' -"
  check "slist RAM Total matches /proc/meminfo" "$(( $(awk '/^MemTotal/ {print $2}' /proc/meminfo) * 1024 ))" sh -c "\"$RTZ\" slist | grep \"'RAM Total'\" | sed -E 's/.*value: ([0-9]+).*/\\1/'"
  check "slist --tree prints a tree" "└─ historic: true" sh -c "\"$RTZ\" slist --tree | grep -m1 -oE '└─ historic: true'"
fi

# --- small pm2 gaps ----------------------------------------------------------
check "examples prints pm2's usage examples" "  \$ rtz start app.js --name app" sh -c "\"$RTZ\" examples | grep -F -m1 'rtz start app.js'"
echo '{"apps":[{"name":"pipe-a","script":"/bin/sleep","args":"100"},{"name":"pipe-b","script":"/bin/sleep","args":"100","name_prefix":"grp"}]}' > pipe.json
rtz start - < pipe.json >/dev/null
check "start - reads the apps from stdin" "online online" sh -c "echo \$(\"$RTZ\" jlist | jq -r '.[] | select(.name==\"pipe-a\" or .name==\"grp:pipe-b\") | .pm2_env.status')"
check "name_prefix prefixes the name" "1" sh -c "\"$RTZ\" jlist | jq '[.[] | select(.name==\"grp:pipe-b\")] | length'"
before=$(field '.[] | select(.name=="pipe-a") | .pm2_env.restart_time')
echo '{"name":"pipe-a","script":"/bin/sleep","args":"100"}' | rtz restart - >/dev/null
check "restart - restarts a single app object" "$((before + 1))" field '.[] | select(.name=="pipe-a") | .pm2_env.restart_time'
echo '{"name":"pipe-ghost","script":"/bin/sleep","args":"100"}' | rtz restart - >/dev/null
check "restart - skips apps that are not running" "0" field '[.[] | select(.name=="pipe-ghost")] | length'
echo '[{"name":"pipe-a","script":"/bin/sleep"}]' | rtz stop - >/dev/null
check "stop - stops the listed apps" "stopped" field '.[] | select(.name=="pipe-a") | .pm2_env.status'
rtz logs '/^grp:/' --nostream --lines 1 > rx.txt 2>&1
check "logs /regex/ picks apps by name" "1 0" sh -c "echo \$(grep -c 'grp-pipe-b-out.log last' rx.txt) \$(grep -c 'pipe-a' rx.txt)"
check "a bad /regex/ is a plain target" "[RTZ][ERROR] Process or Namespace /(/ not found" sh -c "\"$RTZ\" logs '/(/' --nostream --lines 1 2>&1 | tail -1"
echo '{"name":"pipe-a","script":"/bin/sleep"}' | rtz delete - >/dev/null; rtz delete grp:pipe-b >/dev/null
rm -f pipe.json rx.txt
cat > stubborn-child.sh <<'EOF'
#!/bin/sh
sh -c 'trap "" INT TERM; exec sleep 4343' &
echo started
wait
EOF
chmod +x stubborn-child.sh
rtz start stubborn-child.sh --name tree2 -k 800 -o tree2.log >/dev/null
wait_log tree2.log started
t0=$(date +%s%N); rtz stop tree2 >/dev/null; ms=$(( ($(date +%s%N) - t0) / 1000000 ))
check "stop waits for the process group, then SIGKILLs it" "yes 0" sh -c "[ $ms -ge 800 ] && echo yes \$(pgrep -x sleep -a | grep -c 4343) || echo '$ms ms'"
check "the wait polls every kill_retry_time" "yes" sh -c "[ \$(grep -c 'failed to kill - retrying in 100ms' \"$RTZ_HOME/rtz.log\") -ge 5 ] && echo yes"
rtz delete tree2 >/dev/null
echo '{"name":"tree3","script":"./stubborn-child.sh","kill_retry_time":300,"kill_timeout":700,"out_file":"tree3.log"}' > tree3.json
rtz start tree3.json >/dev/null
wait_log tree3.log started
rtz stop tree3 >/dev/null
check "kill_retry_time sets the poll interval" "yes" sh -c "grep -q 'retrying in 300ms' \"$RTZ_HOME/rtz.log\" && echo yes"
rtz delete tree3 >/dev/null
rm -f tree2.log tree3.log tree3.json stubborn-child.sh

# --- deploy: pm2's deploy flow against a local bare repo (host localhost) ---
DEP=$WORK/deploy; mkdir -p "$DEP/src"
(
  cd "$DEP/src" && git init -q -b main . && git config user.email e2e@rtz && git config user.name e2e
  echo v1 > version.txt
  printf '#!/bin/sh\necho "running $(cat version.txt) $GREETING"\nsleep 1000\n' > app.sh && chmod +x app.sh
  cat > ecosystem.json <<EOT
{"apps":[{"name":"deployed","script":"./app.sh","env_local":{"GREETING":"hello"}}],
 "deploy":{"local":{"host":"localhost","repo":"$DEP/bare.git","ref":"origin/main","path":"$DEP/target"},
           "broken":{"host":"localhost","path":"$DEP/target","ref":"origin/main"}}}
EOT
  git add . && git commit -qm one && git clone -q --bare . ../bare.git && git remote add origin ../bare.git && git fetch -q origin
  git clone -q ../bare.git ../work
) >/dev/null 2>&1
cd "$DEP/work"
# The default post-deploy runs `rtz startOrRestart`, so rtz must be on PATH.
dep() { PATH="$(dirname "$RTZ"):$PATH" "$RTZ" deploy "$@" 2>&1; }
out=$(dep ecosystem.json local setup)
check "deploy setup clones the repo and links current" "--> Success v1" echo "$(tail -1 <<<"$out") $(cat "$DEP/target/current/version.txt")"
out=$(dep local)
check "deploy runs the default post-deploy (rtz startOrRestart --env)" "--> Success" tail -1 <<<"$out"
wait_for "the deployed app runs" '.[] | select(.name=="deployed") | .pm2_env.status' online
wait_log "$RTZ_HOME/logs/deployed-out.log" "running v1"
check "the deployed app runs from the deployed tree with its env block" "running v1 hello" head -1 "$RTZ_HOME/logs/deployed-out.log"
(cd "$DEP/src" && echo v2 > version.txt && git commit -qam two && git push -q origin main) >/dev/null 2>&1
dep local >/dev/null
check "deploy updates to the new ref" "$(git -C "$DEP/src" rev-parse --short HEAD)" sed -n 3p <<<"$(dep local curr)"
check "deploy list numbers deploys newest first" "1	$(git -C "$DEP/src" rev-parse HEAD~1)" sed -n 4p <<<"$(dep local list)"
dep local revert 1 >/dev/null
check "deploy revert 1 goes back to the previous deploy" "v1" sed -n 3p <<<"$(dep local exec cat version.txt)"
echo dirty >> version.txt
check "deploy refuses uncommitted changes" "  commit or stash your changes before deploying" grep -m1 commit <<<"$(dep local)"
git checkout -q version.txt
check "deploy of an undefined env fails" "nope environment is not defined in ecosystem.json file" dep nope
check "deploy validates required settings" "Deploy failed Missing required property: repo" echo $(dep broken)
cd "$WORK"; rtz delete deployed >/dev/null

# --- docker runtime --------------------------------------------------------
# Needs a reachable Docker engine and alpine:3; skipped otherwise. Runs in its
# own RTZ_HOME, as it kills its daemon with SIGKILL.
if docker image inspect alpine:3 >/dev/null 2>&1; then
  MAIN_HOME=$RTZ_HOME
  export RTZ_HOME="$MAIN_HOME/docker"
  containers() { docker ps -aq --filter "label=rtz.home=$RTZ_HOME" "$@" | wc -l; }
  mkdir -p "$WORK/dock" && echo "from the host" > "$WORK/dock/file.txt"
  cat > "$WORK/dock/apps.json" <<'EOT'
{"apps": [
  {"name": "box", "runtime": "docker", "image": "alpine:3", "script": "sh",
   "args": ["-c", "echo \"$GREETING ${SECRET:-unset} $(cat file.txt)\"; while true; do read -t 1 l && echo in:$l; done"],
   "volumes": [".:/app:ro"], "container_cwd": "/app", "env": {"GREETING": "hi"}},
  {"name": "stubborn", "runtime": "docker", "image": "alpine:3", "kill_timeout": 1000,
   "script": "sh -c 'trap \"echo ignoring INT\" INT; while true; do sleep 0.1; done'"},
  {"name": "crashy", "runtime": "docker", "image": "alpine:3", "script": "sh -c 'exit 7'",
   "max_restarts": 2, "min_uptime": 5000},
  {"name": "noimage", "runtime": "docker", "image": "rtz-no-such-image:1", "docker_args": ["--pull", "never"]}
]}
EOT
  (cd "$WORK/dock" && SECRET=leak rtz start apps.json >/dev/null)
  wait_for "a docker app goes online once its container exists" '.[] | select(.name=="box") | .pm2_env.status' online
  wait_log "$RTZ_HOME/logs/box-out.log" "hi"
  check "the container gets its env block and volumes, not the shell's env" "hi unset from the host" head -1 "$RTZ_HOME/logs/box-out.log"
  check "the container's ID is listed" "64" field '.[] | select(.name=="box") | .pm2_env.container_id | length'
  sleep 1.2
  check "memory comes from the container's cgroup, not the client" "true" field '.[] | select(.name=="box") | .monit.memory > 0 and .monit.memory < 20000000'
  rtz send 0 ping >/dev/null
  wait_log "$RTZ_HOME/logs/box-out.log" "in:ping"
  check "send reaches the container's stdin" "1" grep -c "in:ping" "$RTZ_HOME/logs/box-out.log"
  wait_for "a missing image is errored at once" '.[] | select(.name=="noimage") | "\(.pm2_env.status) \(.pm2_env.restart_time)"' "errored 0"
  check "the start failure is in the error log" "1" grep -c "rtz: failed to start" "$RTZ_HOME/logs/noimage-error.log"
  wait_for "a crashing container ends errored" '.[] | select(.name=="crashy") | .pm2_env.status' errored 15
  check "the container's exit code is recorded" "7" field '.[] | select(.name=="crashy") | .pm2_env.exit_code'
  wait_for "stubborn container online" '.[] | select(.name=="stubborn") | .pm2_env.status' online
  rtz stop stubborn >/dev/null
  check "kill_timeout ends with the engine killing the container" "stopped 137" field '.[] | select(.name=="stubborn") | "\(.pm2_env.status) \(.pm2_env.exit_code)"'
  check "a stopped container is removed" "1" containers
  rtz delete stubborn crashy noimage >/dev/null
  rtz save >/dev/null
  kill -9 "$(cat "$RTZ_HOME/rtz.pid")"
  sleep 1
  check "a container outlives a daemon killed with SIGKILL" "1" containers
  old=$(docker ps -q --filter "label=rtz.home=$RTZ_HOME")
  rtz resurrect >/dev/null
  wait_for "resurrect starts the container again" '.[] | select(.name=="box") | .pm2_env.status' online
  check "the new daemon removed the leftover container" "" docker ps -q --filter "id=$old"
  check "only the resurrected container runs" "1" containers
  echo '{"name": "c", "runtime": "docker", "image": "alpine:3", "script": "node", "exec_mode": "cluster"}' > "$WORK/dock/cluster.json"
  check "cluster mode for docker apps needs a port" "1" sh -c "\"$RTZ\" start \"$WORK/dock/cluster.json\" 2>&1 | grep -c 'Cluster mode for docker apps needs a port'"
  if docker image inspect node:22-alpine >/dev/null 2>&1; then
    cat > "$WORK/dock/web.js" <<'EOT'
const http = require('http');
http.createServer((req, res) => res.end(`instance ${process.env.NODE_APP_INSTANCE}\n`)).listen(process.env.PORT, () => console.log('up'));
process.on('message', (m) => { console.log('message', m); if (m === 'shutdown') process.exit(0); });
EOT
    cat > "$WORK/dock/web.json" <<'EOT'
{"apps": [
  {"name": "web", "runtime": "docker", "image": "node:22-alpine", "script": "node", "args": ["web.js"],
   "instances": 2, "port": 18765, "volumes": [".:/app:ro"], "container_cwd": "/app", "uid": "1000"},
  {"name": "polite", "runtime": "docker", "image": "node:22-alpine", "script": "node web.js",
   "shutdown_with_message": true, "volumes": [".:/app:ro"], "container_cwd": "/app", "env": {"PORT": "18766"}}
]}
EOT
    (cd "$WORK/dock" && rtz start web.json >/dev/null)
    wait_for "node containers with instances run in cluster mode" '[.[] | select(.name=="web") | "\(.pm2_env.exec_mode) \(.pm2_env.status)"] | unique | join(",")' "cluster_mode online"
    for _ in $(seq 50); do curl -s -m 1 localhost:18765 >/dev/null && break; sleep 0.1; done
    check "both instances serve the daemon's socket on one host port" "instance" sh -c "curl -s -m 2 localhost:18765 | cut -d' ' -f1"
    check "no instance publishes the port itself" "" docker ps --filter "label=rtz.home=$RTZ_HOME" --filter "label=rtz.name=web" --format '{{.Ports}}' | sort -u
    (for _ in $(seq 100); do curl -s -m 2 -o /dev/null -w "%{http_code}\n" localhost:18765; sleep 0.02; done | sort | uniq -c | awk '{print $2"x"$1}' > "$WORK/dock/during.txt") &
    rtz reload web >/dev/null
    wait
    check "a rolling reload of docker instances drops no requests" "200x100" cat "$WORK/dock/during.txt"
    check "the reload replaced both containers" "1,1" field '[.[] | select(.name=="web") | .pm2_env.restart_time] | map(tostring) | join(",")'
    check "only the new containers run" "2" sh -c "docker ps -q --filter label=rtz.home=$RTZ_HOME --filter label=rtz.name=web | wc -l"
    wait_for "a docker app with shutdown_with_message runs" '.[] | select(.name=="polite") | .pm2_env.status' online
    wait_log "$RTZ_HOME/logs/polite-out.log" "up"
    rtz stop polite >/dev/null
    check "stop sends it shutdown over its socket" "message shutdown" tail -1 "$RTZ_HOME/logs/polite-out.log"
    check "it exits on its own, before kill_timeout" "stopped 0" field '.[] | select(.name=="polite") | "\(.pm2_env.status) \(.pm2_env.exit_code)"'
    rtz delete web polite >/dev/null
    check "deleting the apps closes their sockets" "0" sh -c "ls \"$RTZ_HOME/ipc\" | wc -l"
  else
    echo "skip - docker cluster mode (no node:22-alpine)"
  fi
  rtz kill >/dev/null
  check "kill leaves no containers" "0" containers
  export RTZ_HOME=$MAIN_HOME
else
  echo "skip - docker runtime (no Docker engine with alpine:3)"
fi

# --- daemon survives SIGTERM gracefully ------------------------------------
dpid=$(cat "$RTZ_HOME/rtz.pid")
apppid=$(field '.[] | select(.name=="eco-b") | .pid')
kill -TERM "$dpid"
for _ in $(seq 50); do kill -0 "$dpid" 2>/dev/null || break; sleep 0.1; done
kill -0 "$dpid" 2>/dev/null && fail "SIGTERM stops the daemon" || pass "SIGTERM stops the daemon"
kill -0 "$apppid" 2>/dev/null && fail "SIGTERM stops the apps" || pass "SIGTERM stops the apps"

echo
if (( failures > 0 )); then echo "$failures failure(s)"; exit 1; fi
echo "all e2e tests passed"
