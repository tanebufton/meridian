#!/usr/bin/env bash
# Upgrade an existing Meridian install to the latest code, moving Node.js to 22
# first if the server is still on an older version.
#
# Run it from anywhere, as the user that owns the PM2 processes (root under the
# default setup, because the probe worker needs raw sockets):
#
#   bash scripts/upgrade.sh            # asks before upgrading Node
#   bash scripts/upgrade.sh --yes      # no questions (for automation)
#   bash scripts/upgrade.sh --skip-pull  # upgrade Node and rebuild, keep the current code
#
# What it does, in order:
#   1. Checks the checkout has no local changes and records the current commit.
#   2. Stops the Meridian PM2 processes and copies the database to data/backups/.
#   3. Installs Node 22 if Node is older (via nvm if that is how Node was
#      installed, otherwise from the NodeSource apt repository).
#   4. Pulls the latest code, reinstalls dependencies cleanly (native modules
#      such as better-sqlite3 and bcrypt must be rebuilt for the new Node),
#      runs the database migrations and builds both frontends.
#   5. Starts the processes again under the new Node and checks /health on both
#      servers.
# If any step fails, it stops and prints how to roll back.

set -euo pipefail

REQUIRED_NODE_MAJOR=22
APPS=(meridian-api meridian-admin meridian-probe)

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

ok()   { echo -e "${GREEN}✓ $*${NC}"; }
warn() { echo -e "${YELLOW}⚠ $*${NC}"; }
die()  { echo -e "${RED}Error: $*${NC}" >&2; exit 1; }
step() { echo ""; echo "── $*"; }

ASSUME_YES=0
SKIP_PULL=0
for arg in "$@"; do
  case "$arg" in
    -y|--yes) ASSUME_YES=1 ;;
    --skip-pull) SKIP_PULL=1 ;;
    -h|--help) sed -n '2,22p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "unknown option: $arg (see --help)" ;;
  esac
done

confirm() {
  [[ $ASSUME_YES -eq 1 ]] && return 0
  local answer
  read -rp "$1 (y/n): " answer
  [[ "$answer" =~ ^[Yy]$ ]]
}

# Run as root directly, otherwise through sudo
as_root() {
  if [[ $EUID -eq 0 ]]; then "$@"; else sudo "$@"; fi
}

cd "$(dirname "${BASH_SOURCE[0]}")/.."
REPO_DIR=$(pwd)

node_major() {
  command -v node >/dev/null 2>&1 || { echo 0; return; }
  node -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0
}

# Read one value from .env (no export, no evaluation of its contents)
env_value() {
  local key=$1 default=$2 line
  line=$( [[ -f .env ]] && grep -E "^${key}=" .env | tail -n 1 || true )
  line=${line#*=}
  line=${line%\"}; line=${line#\"}
  line=${line%\'}; line=${line#\'}
  echo "${line:-$default}"
}

# ── Rollback help, printed if anything fails after we start changing things
OLD_COMMIT=""
DB_BACKUP=""
STOPPED=0
on_error() {
  local code=$?
  echo ""
  echo -e "${RED}Upgrade stopped (exit code ${code}). Nothing after the failed step was run.${NC}"
  if [[ -n "$OLD_COMMIT" ]]; then
    echo ""
    echo "To go back to the version you had:"
    echo "  cd $REPO_DIR"
    echo "  git reset --hard $OLD_COMMIT"
    if [[ -n "$DB_BACKUP" ]]; then
      echo "  # restore the database copied before the upgrade:"
      echo "  cp '$DB_BACKUP' '$DB_PATH' && rm -f '$DB_PATH-wal' '$DB_PATH-shm'"
    fi
    echo "  npm ci && npm run build"
    echo "  pm2 restart ecosystem.config.js --update-env"
    [[ $NEED_NODE -eq 1 ]] && echo "Node stays on the new version; the old code runs on it too."
  elif [[ $STOPPED -eq 1 ]]; then
    echo "The services were stopped. Start them again with: pm2 start ecosystem.config.js"
  fi
  exit "$code"
}
trap on_error ERR

echo ""
echo "  Meridian upgrade ($REPO_DIR)"

# ── 1. Preflight
step "Checking the install"

[[ -f package.json && -f ecosystem.config.js && -d .git ]] \
  || die "this doesn't look like a Meridian checkout (expected package.json, ecosystem.config.js and .git in $REPO_DIR)"
command -v git >/dev/null || die "git is not installed"
command -v pm2 >/dev/null || die "pm2 is not on PATH. Run this as the user that runs Meridian's PM2 processes."
command -v curl >/dev/null || die "curl is not installed (apt install curl)"

if [[ -n "$(git status --porcelain --untracked-files=no)" ]]; then
  git status --short --untracked-files=no
  die "the checkout has local changes to tracked files. Commit or stash them, then run this again."
fi

OLD_COMMIT=$(git rev-parse HEAD)
ok "Current commit $(git rev-parse --short HEAD) on $(git rev-parse --abbrev-ref HEAD)"

DB_PATH=$(env_value DATABASE_PATH ./data/meridian.db)
[[ "$DB_PATH" = /* ]] || DB_PATH="$REPO_DIR/${DB_PATH#./}"

CURRENT_MAJOR=$(node_major)
if [[ $CURRENT_MAJOR -ge $REQUIRED_NODE_MAJOR ]]; then
  ok "Node.js $(node --version) already meets the minimum (${REQUIRED_NODE_MAJOR})"
  NEED_NODE=0
else
  warn "Node.js $(node --version 2>/dev/null || echo 'not found') is older than ${REQUIRED_NODE_MAJOR}; the latest Meridian won't run on it"
  NEED_NODE=1
fi

NODE_METHOD=""
if [[ $NEED_NODE -eq 1 ]]; then
  NVM_DIR=${NVM_DIR:-$HOME/.nvm}
  NODE_BIN=$(command -v node || true)
  if [[ -s "$NVM_DIR/nvm.sh" && ( -z "$NODE_BIN" || "$NODE_BIN" == "$NVM_DIR"/* ) ]]; then
    NODE_METHOD=nvm
  elif command -v apt-get >/dev/null && { [[ -z "$NODE_BIN" ]] || dpkg -S "$NODE_BIN" >/dev/null 2>&1 || dpkg -S "$(readlink -f "$NODE_BIN")" >/dev/null 2>&1; }; then
    NODE_METHOD=apt
  else
    die "Node at ${NODE_BIN:-?} wasn't installed by nvm or apt, so this script can't upgrade it safely.
Install Node ${REQUIRED_NODE_MAJOR} yourself (https://nodejs.org), make sure 'node --version' shows it, then run this again."
  fi
  echo "Node will be upgraded to ${REQUIRED_NODE_MAJOR} with ${NODE_METHOD}."
  confirm "Stop Meridian, upgrade Node to ${REQUIRED_NODE_MAJOR} and update Meridian now?" || { echo "Nothing changed."; trap - ERR; exit 0; }
else
  confirm "Stop Meridian and update it now?" || { echo "Nothing changed."; trap - ERR; exit 0; }
fi

# ── 2. Stop services and back up the database
step "Stopping Meridian"
for app in "${APPS[@]}"; do
  pm2 stop "$app" >/dev/null 2>&1 && ok "Stopped $app" || warn "$app wasn't running under PM2"
done
STOPPED=1

if [[ -f "$DB_PATH" ]]; then
  BACKUP_DIR="$(dirname "$DB_PATH")/backups"
  mkdir -p "$BACKUP_DIR"
  DB_BACKUP="$BACKUP_DIR/pre-upgrade-$(date +%Y%m%d-%H%M%S).db"
  # The servers are stopped, so the WAL has been checkpointed; copy it too in case
  cp "$DB_PATH" "$DB_BACKUP"
  [[ -f "$DB_PATH-wal" ]] && cp "$DB_PATH-wal" "$DB_BACKUP-wal"
  chmod 600 "$DB_BACKUP"* # contains password hashes and 2FA secrets
  ok "Database copied to $DB_BACKUP"
else
  warn "No database at $DB_PATH, so there is nothing to back up"
fi

# ── 3. Upgrade Node
if [[ $NEED_NODE -eq 1 ]]; then
  step "Upgrading Node.js to ${REQUIRED_NODE_MAJOR}"
  if [[ $NODE_METHOD == nvm ]]; then
    set +u # nvm reads variables that may be unset
    # shellcheck disable=SC1091
    . "$NVM_DIR/nvm.sh"
    nvm install "$REQUIRED_NODE_MAJOR"
    nvm alias default "$REQUIRED_NODE_MAJOR"
    nvm use "$REQUIRED_NODE_MAJOR" >/dev/null
    set -u
    # Global packages belong to each nvm Node version, so PM2 has to be installed again
    npm install -g pm2
  else
    # Same repository setup as NodeSource's own setup_22.x script. It replaces any
    # older NodeSource entry, so an install from setup_20.x moves to 22 as well.
    command -v gpg >/dev/null || as_root apt-get install -y gnupg
    as_root mkdir -p /usr/share/keyrings
    curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
      | as_root gpg --dearmor --yes -o /usr/share/keyrings/nodesource.gpg
    as_root chmod 644 /usr/share/keyrings/nodesource.gpg
    as_root rm -f /etc/apt/sources.list.d/nodesource.list
    printf 'Types: deb\nURIs: https://deb.nodesource.com/node_%s.x\nSuites: nodistro\nComponents: main\nArchitectures: %s\nSigned-By: /usr/share/keyrings/nodesource.gpg\n' \
      "$REQUIRED_NODE_MAJOR" "$(dpkg --print-architecture)" \
      | as_root tee /etc/apt/sources.list.d/nodesource.sources >/dev/null
    printf 'Package: nodejs\nPin: origin deb.nodesource.com\nPin-Priority: 600\n' \
      | as_root tee /etc/apt/preferences.d/nodejs >/dev/null
    as_root apt-get update
    as_root apt-get install -y nodejs
  fi
  hash -r
  [[ $(node_major) -ge $REQUIRED_NODE_MAJOR ]] || die "Node is still $(node --version) after the upgrade"
  ok "Node.js $(node --version), npm $(npm --version)"

  command -v pm2 >/dev/null || npm install -g pm2

  # Restart the PM2 daemon itself so it runs on the new Node. It brings back the
  # saved process list, so stop Meridian again until the rebuild is done.
  pm2 update >/dev/null
  for app in "${APPS[@]}"; do pm2 stop "$app" >/dev/null 2>&1 || true; done
  ok "PM2 daemon restarted on the new Node"
fi

# ── 4. Update the code and rebuild
if [[ $SKIP_PULL -eq 0 ]]; then
  step "Pulling the latest code"
  git pull --ff-only
  ok "Now at $(git rev-parse --short HEAD)"
fi

step "Installing dependencies (clean install, rebuilds native modules)"
npm ci
ok "Dependencies installed"

step "Migrating the database"
npm run migrate
ok "Database migrated"

step "Building the frontends"
npm run build
ok "Frontends built"

# ── 5. Start and check
step "Starting Meridian"
pm2 startOrRestart ecosystem.config.js --update-env >/dev/null
pm2 save >/dev/null
ok "Processes started and saved"

check_health() {
  local name=$1 host=$2 port=$3 i
  [[ "$host" == 0.0.0.0 || "$host" == "::" ]] && host=127.0.0.1
  [[ "$host" == *:* ]] && host="[$host]"
  for i in $(seq 1 15); do
    if curl -fsS --max-time 2 "http://${host}:${port}/health" >/dev/null 2>&1; then
      ok "$name is answering on ${host}:${port}"
      return 0
    fi
    sleep 2
  done
  echo -e "${RED}$name didn't answer on ${host}:${port}/health within 30s. See: pm2 logs $name --lines 50${NC}"
  return 1
}

step "Checking the servers"
HEALTHY=1
check_health meridian-api "$(env_value PUBLIC_HOST 127.0.0.1)" "$(env_value PUBLIC_PORT 3001)" || HEALTHY=0
check_health meridian-admin "$(env_value ADMIN_HOST 127.0.0.1)" "$(env_value ADMIN_PORT 3002)" || HEALTHY=0
if pm2 describe meridian-probe 2>/dev/null | grep -q "status.*online"; then
  ok "meridian-probe is running"
else
  warn "meridian-probe isn't online. See: pm2 logs meridian-probe --lines 50"
  HEALTHY=0
fi
[[ $HEALTHY -eq 1 ]] || false # triggers the rollback help

trap - ERR
echo ""
echo -e "${GREEN}✅ Meridian is upgraded and running on Node $(node --version)${NC}"
[[ -n "$DB_BACKUP" ]] && echo "  Database copy from before the upgrade: $DB_BACKUP"
if [[ $NODE_METHOD == nvm ]]; then
  echo ""
  warn "Node moved to a new nvm folder, so PM2's boot script still points at the old one."
  echo "  Fix it by running: pm2 unstartup, then pm2 startup, and the command it prints."
fi
echo ""
