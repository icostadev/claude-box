#!/usr/bin/env bash
# claude-box — persistent Node/pnpm cache for Vite+, installed as
# `claude-box-vp-cache` inside the image.
#
# Nothing pins a Node version, so Vite+ resolves "latest LTS" (and the latest
# pnpm) on every start and downloads it into the --rm container, where it is
# thrown away: 20-45 s before `claude` launches. This keeps the runtimes in a
# host dir instead and splits the work in two:
#
#   select   (foreground, no network) — point VP_HOME's js_runtime and
#            package_manager at the cache and make the newest cached Node and
#            pnpm this session's default. Milliseconds.
#   refresh  (background) — resolve the current latest LTS Node and latest pnpm
#            and put them in the cache if missing, so the NEXT start picks them
#            up. Never touches the running session's VP_HOME or default.
#
# The runner mounts the host cache at $CACHE. With an empty cache (first start)
# or no mount at all, the session runs on the runtimes baked into the image
# ($SEED); refresh then fills the cache, copying from $SEED what it has rather
# than downloading it. Versions a repo pins (.nvmrc, packageManager) land in the
# cache too, since it backs the same js_runtime/package_manager dirs.
#
# No pruning: a container running alongside may be using any cached version,
# and which versions a repo pins is not known here, so deleting one is not safe.
set -uo pipefail

VP_HOME="${VP_HOME:-/root/.vite-plus}"
CACHE="${CLAUDE_BOX_VP_CACHE:-/var/cache/claude-box-vp}"
# The image's own runtimes, moved out of VP_HOME at build time.
SEED="/opt/claude-box/vp-seed"
# The versions the last successful refresh put in the cache: `node=X`, `pnpm=Y`.
LATEST="$CACHE/latest"
LOCK="$CACHE/refresh.lock"
LOG="$CACHE/refresh.log"
# The refresh touches its lock every 20 s; one untouched for 3 min belongs to a
# container that stopped mid-refresh (quitting claude stops the whole box).
LOCK_STALE_MIN=3

NODE_DIR=js_runtime/node
PNPM_DIR=package_manager/pnpm
node_ok() { [ -x "$1/$NODE_DIR/$2/bin/node" ]; }
pnpm_ok() { [ -x "$1/$PNPM_DIR/$2/pnpm/bin/pnpm" ]; }
semver()  { [[ "${1:-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; }

# Newest valid version under <root>/<dir> by version sort; empty when none.
newest() { # <root> <dir> <check-fn>
  local v best=""
  for v in $(ls -1 "$1/$2" 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+$' | sort -V); do
    "$3" "$1" "$v" && best="$v"
  done
  printf '%s' "$best"
}

recorded() { # node|pnpm — what the last refresh recorded
  [ -f "$LATEST" ] && sed -n "s/^$1=//p" "$LATEST" | head -1
}

have_cache() { [ -d "$CACHE" ] && [ -w "$CACHE" ]; }

cmd_select() {
  local root="$SEED" node pnpm
  # The image links js_runtime/package_manager to $SEED. Re-point them at the
  # cache once it holds a usable Node and pnpm; until then this session stays
  # on the seed, and Vite+ never has to download its default.
  if have_cache && [ -L "$VP_HOME/js_runtime" ] && [ -L "$VP_HOME/package_manager" ] \
     && [ -n "$(newest "$CACHE" "$NODE_DIR" node_ok)" ] \
     && [ -n "$(newest "$CACHE" "$PNPM_DIR" pnpm_ok)" ]; then
    ln -sfn "$CACHE/js_runtime" "$VP_HOME/js_runtime"
    ln -sfn "$CACHE/package_manager" "$VP_HOME/package_manager"
    root="$CACHE"
  fi

  # Prefer what the last refresh installed (latest LTS, latest pnpm) over the
  # newest cached overall, which may be a repo pin rather than an LTS.
  node="$(recorded node)"; node_ok "$root" "$node" || node="$(newest "$root" "$NODE_DIR" node_ok)"
  pnpm="$(recorded pnpm)"; pnpm_ok "$root" "$pnpm" || pnpm="$(newest "$root" "$PNPM_DIR" pnpm_ok)"

  # An exact default makes Vite+ use the installed version with no LTS lookup.
  # It goes to the container's own VP_HOME/config.json, so it lasts for this
  # session only: nothing is pinned in the image or in any repo.
  local args=()
  [ -n "$node" ] && args+=("$node")
  [ -n "$pnpm" ] && args+=("pnpm@$pnpm")
  [ "${#args[@]}" -gt 0 ] && vp env default "${args[@]}" >/dev/null 2>&1
  return 0
}

log() { printf '%s %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

# Lock with mkdir: atomic on the host dir and visible across containers (each
# is its own VM, so flock would not be). See LOCK_STALE_MIN for staleness.
acquire_lock() {
  mkdir "$LOCK" 2>/dev/null && return 0
  if [ -n "$(find "$LOCK" -maxdepth 0 -mmin +"$LOCK_STALE_MIN" 2>/dev/null)" ]; then
    rm -rf "$LOCK" && mkdir "$LOCK" 2>/dev/null && return 0
  fi
  return 1
}

# Copy a version the image already has into the cache: a temp dir on the same
# filesystem, then a rename, so a reader never sees a half-copied version.
copy_seed() { # <dir> <version>
  local tmp="$CACHE/.tmp/$2.$$"
  mkdir -p "$CACHE/.tmp" "$CACHE/$1" && rm -rf "$tmp" \
    && cp -a "$SEED/$1/$2" "$tmp" && mv -T "$tmp" "$CACHE/$1/$2" \
    && log "copied $1/$2 from the image"
  local rc=$?; rm -rf "$tmp"; return $rc
}

cmd_refresh() {
  have_cache || return 0
  acquire_lock || { log "refresh already running elsewhere, skipping" >>"$LOG"; return 0; }
  # A private VP_HOME whose runtime dirs are the cache: installs land there, and
  # the session's own VP_HOME (links, config.json default) is never touched.
  # Heartbeat, so a live refresh (a slow download) never looks stale.
  ( while sleep 20; do touch "$LOCK" 2>/dev/null || exit 0; done ) &
  # Globals, not locals: the EXIT trap runs after this function has returned.
  beat=$!
  home="/tmp/claude-box-vp-home.$$"
  trap 'kill "$beat" 2>/dev/null; rm -rf "$LOCK" "$home"' EXIT
  # Leftovers of a copy cut short by a stopped container; we hold the lock.
  rm -rf "$CACHE/.tmp"
  # Keep the log small: one previous generation.
  [ -f "$LOG" ] && [ "$(wc -c <"$LOG")" -gt 262144 ] && mv -f "$LOG" "$LOG.1"
  exec >>"$LOG" 2>&1

  log "refresh start (container $(hostname))"
  mkdir -p "$home" "$CACHE/$NODE_DIR" "$CACHE/$PNPM_DIR" || return 0
  local x
  for x in bin current; do ln -s "$VP_HOME/$x" "$home/$x"; done
  cp "$VP_HOME/config.json" "$home/config.json" 2>/dev/null
  ln -s "$CACHE/js_runtime" "$home/js_runtime"
  ln -s "$CACHE/package_manager" "$home/package_manager"
  vpx() { VP_HOME="$home" "$VP_HOME/bin/vp" "$@"; }

  local node pnpm
  node="$(vpx env list-remote --lts --json --sort desc 2>/dev/null \
          | jq -r '[.node[] | select(.latest_lts)][0].version // empty')"
  pnpm="$(vpx env list-remote pnpm --json --sort desc 2>/dev/null \
          | jq -r '[.package_managers.pnpm[] | select(.latest)][0].version // empty')"
  if ! semver "$node" || ! semver "$pnpm"; then
    log "could not resolve latest versions (offline?): node='$node' pnpm='$pnpm'"
    # Offline first start: still seed the cache with the image's newest.
    semver "$node" || node="$(newest "$SEED" "$NODE_DIR" node_ok)"
    semver "$pnpm" || pnpm="$(newest "$SEED" "$PNPM_DIR" pnpm_ok)"
    semver "$node" && semver "$pnpm" || return 0
  fi

  local want=()
  if ! node_ok "$CACHE" "$node"; then
    node_ok "$SEED" "$node" && copy_seed "$NODE_DIR" "$node" || want+=("$node")
  fi
  if ! pnpm_ok "$CACHE" "$pnpm"; then
    pnpm_ok "$SEED" "$pnpm" && copy_seed "$PNPM_DIR" "$pnpm" || want+=("pnpm@$pnpm")
  fi
  if [ "${#want[@]}" -gt 0 ]; then
    log "downloading ${want[*]}"
    vpx env install "${want[@]}"   # explicit versions: no default changes
  fi

  if node_ok "$CACHE" "$node" && pnpm_ok "$CACHE" "$pnpm"; then
    printf 'node=%s\npnpm=%s\n' "$node" "$pnpm" >"$LATEST.tmp.$$" && mv -f "$LATEST.tmp.$$" "$LATEST"
    log "cache holds node $node, pnpm $pnpm; the next start uses them"
  else
    rm -f "$LATEST.tmp.$$"
    log "refresh incomplete; the next start keeps the newest cached versions"
  fi
}

case "${1:-}" in
  select)  cmd_select ;;
  refresh)
    if [ "${2:-}" = "--background" ]; then
      # Detached and silent: its own session, no tty, so it outlives the
      # entrypoint's exec into `claude` and never writes to the terminal.
      have_cache && setsid -f "$0" refresh </dev/null >/dev/null 2>&1
    else
      cmd_refresh
    fi ;;
  *) echo "usage: claude-box-vp-cache select | refresh [--background]" >&2; exit 2 ;;
esac
exit 0
