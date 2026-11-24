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

# --- logs streaming ----------------------------------------------------------
rtz logs eco-a --raw --lines 0 > stream.txt 2>&1 &
logs_pid=$!
sleep 0.5
rtz restart eco-a >/dev/null
sleep 0.7
kill $logs_pid 2>/dev/null; wait $logs_pid 2>/dev/null
grep -q "hello from eco-a with prod" stream.txt && pass "logs streams new output" || fail "logs streams new output ($(cat stream.txt))"
grep -q "to stderr" stream.txt && pass "logs streams stderr too" || fail "logs streams stderr too"
rtz flush eco-a >/dev/null
check "flush empties the log files" "0" sh -c "cat \"$RTZ_HOME/logs/eco-a-out.log\" \"$RTZ_HOME/logs/eco-a-error.log\" | wc -c"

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
