#!/bin/zsh
# p51ctl.sh — status / start / stop / restart / logs / rebuild / open for the p51 Local Automator.
#
# Machine-aware:
#   * Postgres: Homebrew (`brew services`) or Postgres.app, whichever is installed.
#   * Backend:  if ~/Library/LaunchAgents/net.cognosa.p51.plist exists the backend is managed by
#               launchd (KeepAlive) and start/stop/restart go through launchctl. Otherwise `start`
#               execs uvicorn in the foreground (Ctrl-C stops it).
#   * Frontend: pre-built SPA in backend/static served by the backend at /app/. `rebuild` runs
#               `npm run build` in frontend/ (vite outDir is ../backend/static). No vite dev server
#               is needed to use the app.
#
# Usage: scripts/p51ctl.sh [status|start|stop|restart|logs|rebuild|open]   (default: status)

set -u
REPO="${P51_REPO:-$HOME/p51-local-automator}"
PORT="${PORT:-8000}"
LABEL="net.cognosa.p51"
PLIST="$HOME/Library/LaunchAgents/$LABEL.plist"
URL="http://localhost:$PORT"
cd "$REPO" || { echo "repo not found: $REPO"; exit 1; }

have_agent() { [[ -f "$PLIST" ]]; }
agent_pid()  { launchctl list 2>/dev/null | awk -v l="$LABEL" '$3==l {print $1}'; }

pg_ready() {
  if command -v pg_isready >/dev/null 2>&1; then pg_isready -q 2>/dev/null; return; fi
  local app=/Applications/Postgres.app/Contents/Versions/latest/bin/pg_isready
  [[ -x $app ]] && "$app" -h localhost -q 2>/dev/null
}

pg_start() {
  if pg_ready; then return 0; fi
  local svc
  svc=$(brew services list 2>/dev/null | awk '/^postgresql/ {print $1; exit}')
  if [[ -n $svc ]]; then
    echo "Postgres ($svc) not accepting connections — brew services start $svc"
    brew services start "$svc" >/dev/null
  elif [[ -d /Applications/Postgres.app ]]; then
    echo "Postgres not accepting connections — launching Postgres.app"
    open -a Postgres
  else
    echo "Postgres is down and no Homebrew service or Postgres.app was found"; return 1
  fi
  for _ in {1..30}; do pg_ready && return 0; sleep 1; done
  echo "Postgres did not come up in 30s"; return 1
}

version_json() { curl -s -m 5 "$URL/api/v1/system/version"; }

build_stale() {
  # 0 (true) if any frontend source is newer than the built index.html, or the build is missing.
  [[ -f backend/static/index.html ]] || return 0
  [[ -n $(find frontend/src frontend/index.html frontend/package.json -newer backend/static/index.html 2>/dev/null | head -1) ]]
}

status() {
  if pg_ready; then echo "postgres : up"; else echo "postgres : DOWN"; fi
  if have_agent; then
    local pid; pid=$(agent_pid)
    if [[ -n $pid && $pid != "-" ]]; then echo "backend  : LaunchAgent $LABEL running (pid $pid)"
    else echo "backend  : LaunchAgent $LABEL loaded but NOT running (pid '$pid')"; fi
  else
    local lp; lp=$(lsof -ti :"$PORT" 2>/dev/null | head -1)
    if [[ -n $lp ]]; then echo "backend  : foreground process on :$PORT (pid $lp), no LaunchAgent"
    else echo "backend  : not running (no LaunchAgent, nothing on :$PORT)"; fi
  fi
  local v; v=$(version_json)
  if [[ -n $v ]]; then
    echo "version  : $v"
    local db exp; db=$(echo "$v" | sed -n 's/.*"db_revision":"\([^"]*\)".*/\1/p'); exp=$(echo "$v" | sed -n 's/.*"expected_db_revision":"\([^"]*\)".*/\1/p')
    [[ $db == "$exp" ]] && echo "db rev   : matches head ($db)" || echo "db rev   : MISMATCH applied=$db expected=$exp  -> run: alembic upgrade head && $0 restart"
    local code; code=$(curl -s -m 5 -L -o /dev/null -w '%{http_code}' "$URL/app/")
    echo "spa      : GET /app/ -> $code"
  else
    echo "version  : no response from $URL (backend not serving)"
  fi
  if build_stale; then echo "frontend : build in backend/static is STALE or missing -> $0 rebuild"
  else echo "frontend : build current ($(stat -f '%Sm' backend/static/index.html))"; fi
}

start() {
  pg_start || exit 1
  if have_agent; then
    local pid; pid=$(agent_pid)
    if [[ -n $pid && $pid != "-" ]]; then echo "already running (pid $pid)"; return 0; fi
    if [[ -z $pid ]]; then
      echo "bootstrapping $LABEL"; launchctl bootstrap "gui/$(id -u)" "$PLIST"
    else
      echo "kickstarting $LABEL"; launchctl kickstart "gui/$(id -u)/$LABEL"
    fi
  else
    if lsof -ti :"$PORT" >/dev/null 2>&1; then echo "port $PORT already in use:"; lsof -i :"$PORT" -P -n | tail -n +2; exit 1; fi
    local py=python3; [[ -x venv/bin/python ]] && py=venv/bin/python
    echo "no LaunchAgent on this machine — starting uvicorn in the foreground (Ctrl-C stops it)"
    exec "$py" -m uvicorn backend.main:app --host 0.0.0.0 --port "$PORT"
  fi
  wait_up
}

wait_up() {
  for _ in {1..30}; do [[ -n $(version_json) ]] && { echo "backend up: $URL/app/"; return 0; }; sleep 1; done
  echo "backend did not answer in 30s — check: $0 logs"; return 1
}

stop() {
  if have_agent; then
    echo "stopping $LABEL (KeepAlive job: use 'launchctl bootout' only if you want it to stay down across logins)"
    launchctl kill SIGTERM "gui/$(id -u)/$LABEL" 2>/dev/null || true
  else
    local lp; lp=$(lsof -ti :"$PORT" 2>/dev/null); [[ -n $lp ]] && kill $lp && echo "killed $lp" || echo "nothing on :$PORT"
  fi
}

restart() {
  if have_agent; then echo "launchctl kickstart -k $LABEL"; launchctl kickstart -k "gui/$(id -u)/$LABEL"; wait_up
  else stop; sleep 1; start; fi
}

logs() { tail -n "${1:-40}" logs/uvicorn.err.log; }

rebuild() {
  echo "building SPA -> backend/static"
  (cd frontend && npm run build) || { echo "frontend build FAILED"; exit 1; }
  echo "build done; the backend serves the new files without a restart (StaticFiles reads from disk)."
}

case "${1:-status}" in
  status)  status ;;
  start)   start ;;
  stop)    stop ;;
  restart) restart ;;
  logs)    logs "${2:-40}" ;;
  rebuild) rebuild ;;
  open)    open "$URL/app/" ;;
  *) echo "usage: $0 [status|start|stop|restart|logs [n]|rebuild|open]"; exit 2 ;;
esac
