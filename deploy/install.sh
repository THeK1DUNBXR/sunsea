#!/usr/bin/env bash
# =============================================================================
# SUNSEA ERP - one-command installer for Debian 12/13
#
#   curl -fsSL https://raw.githubusercontent.com/Kaizen-Infinities/sunsea/main/deploy/install.sh \
#     | sudo bash -s -- [flags]
#   sudo bash deploy/install.sh [flags]          (from a checkout)
#
# Idempotent: re-running upgrades in place and never overwrites secrets,
# passwords or data. Run with --help for all flags.
#
# Design notes
#  * Templates (nginx, systemd, ...) are heredocs in THIS file. The operations
#    CLI (deploy/sunsea) is the only thing read from the cloned repository.
#  * The whole script lives in functions and `main` is invoked on the last line,
#    so bash has parsed everything before any child process can touch stdin
#    (matters for `curl | bash`).
# =============================================================================
set -Eeuo pipefail
umask 022

INSTALLER_VERSION="1.0.0"

# ---- fixed layout ----------------------------------------------------------
readonly APP_USER="sunsea"
readonly BASE_DIR="/opt/sunsea"
readonly APP_DIR="$BASE_DIR/app"
readonly CONF_DIR="/etc/sunsea"
readonly CONF_FILE="$CONF_DIR/install.conf"
readonly ENV_FILE="$CONF_DIR/backend.env"
readonly CRED_FILE="$CONF_DIR/git-credentials"
readonly TLS_DIR="$CONF_DIR/tls"
readonly DATA_DIR="/var/lib/sunsea"
readonly UPLOADS_DIR="$DATA_DIR/uploads"
readonly BACKUP_DIR="/var/backups/sunsea"
readonly LOG_FILE="/var/log/sunsea-install.log"
readonly CLI_PATH="/usr/local/bin/sunsea"
readonly ROOT_CRED_FILE="/root/sunsea-credentials.txt"
readonly DB_NAME="sunsea_erp"
readonly DB_USER="sunsea"
readonly APP_PORT=5000
readonly NGINX_SITE="/etc/nginx/sites-available/sunsea"
readonly NGINX_SNIPPET="/etc/nginx/snippets/sunsea-app.conf"
readonly STEP_TOTAL=15

# ---- options (defaults; overridden by install.conf, then by flags) ---------
DOMAIN=""
EMAIL=""
PUBLIC_URL=""
PUBLIC_URL_EXPLICIT=0
BRANCH="main"
REPO="https://github.com/Kaizen-Infinities/sunsea"
SOURCE="git"
ADMIN_USER="sunsea-admin"
SELF_SIGNED=0
SKIP_FIREWALL=0
BACKUP_KEEP=14
APP_ADMIN_EMAIL=""
TLS_MODE="none"
# flag-only (never persisted)
GIT_TOKEN=""
SSH_KEYS=()
SSH_KEY_URL=""
HARDEN_SSH=0
TS_AUTHKEY=""
TIMEZONE=""
ASSUME_YES=0
FORCE_PLAIN=0
APP_ADMIN_USER="superadmin"
APP_ADMIN_FULLNAME="Super Admin"
APP_ADMIN_PASSWORD="${SUNSEA_ADMIN_PASSWORD:-}"      # secrets only via env, never argv
SMTP_HOST="" SMTP_PORT="" SMTP_USER="" SMTP_FROM="" SMTP_FROM_NAME="" SMTP_ENC=""
SMTP_PASS="${SUNSEA_SMTP_PASS:-}"
IK_PUBLIC="" IK_URL=""
IK_PRIVATE="${SUNSEA_IMAGEKIT_PRIVATE_KEY:-}"

# ---- runtime state ---------------------------------------------------------
STEP_NO=0
FIRST_INSTALL=0
INTERACTIVE=0
LOCAL_ROOT=""
PRIMARY_IP=""
ADMIN_PASSWORD_GENERATED=""
SSH_KEYS_INSTALLED=0
APT_UPDATED=0
TLS_NOTE=""
BACKEND_OK=0
UI_MODE=plain
EXISTING_ADMIN=0
ADMIN_UPDATE=0
ADMIN_NEW_USER="" ADMIN_NEW_EMAIL="" ADMIN_NEW_FULLNAME="" ADMIN_NEW_PASSWORD=""
PENDING_USERS=()      # "user<SEP>email<SEP>name<SEP>role<SEP>password"
CREATED_USERS=()      # "label<SEP>user<SEP>password" (shown once at the end)
SEP=$'\x1f'
NL=$'\n'

# =============================================================================
# Logging helpers
# =============================================================================
ts()   { date '+%Y-%m-%d %H:%M:%S'; }
log()  { printf '[%s] %s\n' "$(ts)" "$*"; }
warn() { printf '[%s] WARNING: %s\n' "$(ts)" "$*" >&2; }
die()  {
  printf '[%s] ERROR: %s\n' "$(ts)" "$*" >&2
  printf '       Log: %s\n' "$LOG_FILE" >&2
  exit 1
}
step() {
  STEP_NO=$((STEP_NO + 1))
  printf '\n[%s] ===== [%d/%d] %s =====\n' "$(ts)" "$STEP_NO" "$STEP_TOTAL" "$*"
}

# shellcheck disable=SC2329  # invoked via the ERR trap
on_err() {
  local rc=$1 line=$2 cmd=$3
  {
    printf '\n[%s] INSTALL FAILED (exit %s) at line %s: %s\n' "$(ts)" "$rc" "$line" "$cmd"
    printf '       Step %s of %s. Full log: %s\n' "$STEP_NO" "$STEP_TOTAL" "$LOG_FILE"
    printf '       The installer is idempotent: fix the cause and re-run the same command.\n'
  } >&4 2>/dev/null || true
  {
    printf '[%s] ERR trap: exit %s line %s cmd: %s\n' "$(ts)" "$rc" "$line" "$cmd"
  } >>"$LOG_FILE" 2>/dev/null || true
}

setup_logging() {
  touch "$LOG_FILE"
  chmod 640 "$LOG_FILE"
  exec 3>&1 4>&2            # fd3/fd4 = the real terminal (not logged; used for secrets)
  exec > >(tee -a "$LOG_FILE") 2>&1
  trap 'on_err $? $LINENO "$BASH_COMMAND"' ERR
  log "SUNSEA installer v$INSTALLER_VERSION started (args: redacted)"
}

# =============================================================================
# Small utilities
# =============================================================================
have() { command -v "$1" >/dev/null 2>&1; }
os_field() { grep -m1 "^$1=" /etc/os-release 2>/dev/null | cut -d= -f2- | tr -d '"'; }

retry() { # retry <n> cmd...
  local n=$1 i=1
  shift
  until "$@"; do
    if [[ $i -ge $n ]]; then return 1; fi
    warn "command failed (attempt $i/$n): $1 ... retrying in $((i * 5))s"
    sleep $((i * 5))
    i=$((i + 1))
  done
}

rand_alnum() { # rand_alnum <len>  (len <= 60)
  local s
  s=$(openssl rand -base64 96 | tr -dc 'A-Za-z0-9')
  printf '%s' "${s:0:$1}"
}

# write_file <mode> <owner:group> <path>  (content on stdin)
write_file() {
  local mode=$1 owner=$2 path=$3 tmp
  tmp=$(mktemp)
  cat >"$tmp"
  install -D -m "$mode" -o "${owner%%:*}" -g "${owner##*:}" "$tmp" "$path"
  rm -f "$tmp"
}

# env_get KEY FILE -> value (no quotes handling; installer-written values are bare)
env_get() {
  local k=$1 f=$2
  [[ -f $f ]] || return 0
  awk -v k="$k" 'index($0, k"=")==1 {sub(/^[^=]*=/, ""); v=$0} END{print v}' "$f"
}
env_has() { [[ -n "$(env_get "$1" "$2")" ]]; }

# env_set KEY VALUE FILE : replace or append, preserving file mode/owner.
# Uses ENVIRON so no sed-escaping problems with & | / \ in values.
env_set() {
  local k=$1 v=$2 f=$3 tmp
  tmp=$(mktemp)
  K="$k" V="$v" awk '
    BEGIN { k = ENVIRON["K"]; v = ENVIRON["V"]; done = 0 }
    index($0, k "=") == 1 && !done { print k "=" v; done = 1; next }
    { print }
    END { if (!done) print k "=" v }
  ' "$f" >"$tmp"
  cat "$tmp" >"$f"
  rm -f "$tmp"
}

# conf_set KEY VALUE : persist to install.conf as shell-safe KEY=%q
conf_set() {
  local k=$1 v=$2 tmp
  tmp=$(mktemp)
  if [[ -f $CONF_FILE ]]; then grep -v "^${k}=" "$CONF_FILE" >"$tmp" || true; fi
  printf '%s=%q\n' "$k" "$v" >>"$tmp"
  install -m 644 -o root -g root "$tmp" "$CONF_FILE"
  rm -f "$tmp"
}

apt_update_once() {
  if [[ $APT_UPDATED -eq 0 ]]; then
    retry 3 apt-get update -qq
    APT_UPDATED=1
  fi
}
apt_install() {
  apt_update_once
  retry 3 apt-get install -y -qq --no-install-recommends \
    -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
    -o DPkg::Lock::Timeout=120 "$@"
}

# unit_changed: write a unit/config file; returns 0 if content changed.
write_if_changed() { # write_if_changed <mode> <owner:group> <path>  (stdin)
  local mode=$1 owner=$2 path=$3 tmp
  tmp=$(mktemp)
  cat >"$tmp"
  if [[ -f $path ]] && cmp -s "$tmp" "$path"; then
    rm -f "$tmp"
    return 1
  fi
  install -D -m "$mode" -o "${owner%%:*}" -g "${owner##*:}" "$tmp" "$path"
  rm -f "$tmp"
  return 0
}

wait_http() { # wait_http <url> <seconds>
  local url=$1 secs=$2 i
  for ((i = 0; i < secs; i++)); do
    if curl -fsS -o /dev/null --max-time 3 "$url" 2>/dev/null; then return 0; fi
    sleep 1
  done
  return 1
}

primary_ip() {
  local ip=""
  ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}') || true
  if [[ -z $ip ]]; then ip=$(hostname -I 2>/dev/null | awk '{print $1}') || true; fi
  printf '%s' "${ip:-127.0.0.1}"
}

ssh_ports() {
  local p
  p=$(sshd -T 2>/dev/null | awk '$1=="port"{print $2}' | sort -un | tr '\n' ' ') || true
  if [[ -z ${p// /} ]]; then
    p=$(ss -tlnp 2>/dev/null | awk '/sshd/ {n=split($4,a,":"); print a[n]}' | sort -un | tr '\n' ' ') || true
  fi
  printf '%s' "${p:-22}"
}

# run a command as the app user inside a directory
as_app() { # as_app <dir> cmd...
  local dir=$1
  shift
  (
    cd "$dir"
    runuser -u "$APP_USER" -- env \
      HOME="$DATA_DIR" \
      npm_config_cache="$DATA_DIR/.npm" \
      PUPPETEER_SKIP_DOWNLOAD=true \
      NODE_OPTIONS=--max-old-space-size=2048 \
      "$@"
  )
}

git_cmd() { # git as root against the app checkout (owned by sunsea => safe.directory)
  local cred=()
  if [[ -f $CRED_FILE ]]; then
    cred=(-c "credential.helper=" -c "credential.helper=store --file=$CRED_FILE")
  fi
  GIT_TERMINAL_PROMPT=0 git -c "safe.directory=$APP_DIR" "${cred[@]}" "$@"
}

# =============================================================================
# CLI parsing
# =============================================================================
usage() {
  cat <<'EOF'
SUNSEA ERP installer (Debian 12/13)

Usage: sudo bash install.sh [flags]

Site / TLS
  --domain NAME            Public DNS name (nginx server_name; TLS if --email too)
  --email ADDR             Let's Encrypt contact (with --domain => certbot + redirect)
  --public-url URL         Override the public URL (http(s)://host[:port], no path)
  --self-signed            LAN-only HTTPS with a self-signed certificate
Source
  --branch NAME            Git branch to deploy (default: main)
  --repo URL               Git repository URL
  --git-token TOKEN        Token for a private repo (stored in /etc/sunsea/git-credentials, 600)
  --source local           Deploy the checkout this script lives in instead of cloning
Remote support access
  --admin-user NAME        Admin login to create (default: sunsea-admin, in group sudo)
  --ssh-key "PUBKEY"       Add an SSH public key to the admin user (repeatable)
  --ssh-key-url URL        Fetch keys, e.g. https://github.com/<user>.keys
  --harden-ssh             Disable SSH password + root login (needs >=1 key installed)
  --tailscale-authkey KEY  Install Tailscale and join the tailnet with SSH enabled
System
  --timezone TZ            e.g. Asia/Kolkata (default: keep current)
  --backup-keep DAYS       Backup retention in days (default: 14)
  --app-admin-user NAME    Username of the initial ERP super admin (default: superadmin)
  --admin-email ADDR       Email for the initial ERP super admin
  --smtp-host H --smtp-port P --smtp-user U --smtp-from ADDR --smtp-encryption SSL|TLS
  --imagekit-public-key K --imagekit-url URL   Use ImageKit cloud storage instead of local
  (secrets are read from the environment, not argv: SUNSEA_ADMIN_PASSWORD,
   SUNSEA_SMTP_PASS, SUNSEA_IMAGEKIT_PRIVATE_KEY)
  --plain                  Use plain prompts instead of the whiptail wizard
  --skip-firewall          Do not configure ufw
  -y, --yes                Non-interactive; accept non-Debian / warnings
  -h, --help               This help
  --version                Print installer version
EOF
}

parse_args() {
  local a k v
  while [[ $# -gt 0 ]]; do
    a=$1
    shift
    if [[ $a == --*=* ]]; then # normalise --flag=value
      k=${a%%=*}
      v=${a#*=}
      set -- "$k" "$v" "$@"
      continue
    fi
    case "$a" in
      --domain)             need_val "$a" "$#"; DOMAIN=$1; PUBLIC_URL_EXPLICIT=0; shift ;;
      --email)              need_val "$a" "$#"; EMAIL=$1; shift ;;
      --public-url)         need_val "$a" "$#"; PUBLIC_URL=${1%/}; PUBLIC_URL_EXPLICIT=1; shift ;;
      --branch)             need_val "$a" "$#"; BRANCH=$1; shift ;;
      --repo)               need_val "$a" "$#"; REPO=$1; shift ;;
      --git-token)          need_val "$a" "$#"; GIT_TOKEN=$1; shift ;;
      --source)             need_val "$a" "$#"; SOURCE=$1; shift ;;
      --admin-user)         need_val "$a" "$#"; ADMIN_USER=$1; shift ;;
      --ssh-key)            need_val "$a" "$#"; SSH_KEYS+=("$1"); shift ;;
      --ssh-key-url)        need_val "$a" "$#"; SSH_KEY_URL=$1; shift ;;
      --harden-ssh)         HARDEN_SSH=1 ;;
      --tailscale-authkey)  need_val "$a" "$#"; TS_AUTHKEY=$1; shift ;;
      --timezone)           need_val "$a" "$#"; TIMEZONE=$1; shift ;;
      --self-signed)        SELF_SIGNED=1 ;;
      --backup-keep)        need_val "$a" "$#"; BACKUP_KEEP=$1; shift ;;
      --admin-email)        need_val "$a" "$#"; APP_ADMIN_EMAIL=$1; shift ;;
      --app-admin-user)     need_val "$a" "$#"; APP_ADMIN_USER=$1; shift ;;
      --smtp-host)          need_val "$a" "$#"; SMTP_HOST=$1; shift ;;
      --smtp-port)          need_val "$a" "$#"; SMTP_PORT=$1; shift ;;
      --smtp-user)          need_val "$a" "$#"; SMTP_USER=$1; shift ;;
      --smtp-from)          need_val "$a" "$#"; SMTP_FROM=$1; shift ;;
      --smtp-encryption)    need_val "$a" "$#"; SMTP_ENC=$1; shift ;;
      --imagekit-public-key) need_val "$a" "$#"; IK_PUBLIC=$1; shift ;;
      --imagekit-url)       need_val "$a" "$#"; IK_URL=$1; shift ;;
      --plain)              FORCE_PLAIN=1 ;;
      --skip-firewall)      SKIP_FIREWALL=1 ;;
      -y | --yes)           ASSUME_YES=1 ;;
      -h | --help)          usage; exit 0 ;;
      --version)            echo "sunsea-installer $INSTALLER_VERSION"; exit 0 ;;
      *) printf 'Unknown option: %s\n\n' "$a" >&2; usage >&2; exit 2 ;;
    esac
  done
}

need_val() { # need_val <flag> <remaining-arg-count>
  if [[ $2 -lt 1 ]]; then
    printf 'Option %s requires a value\n' "$1" >&2
    exit 2
  fi
}

validate_args() {
  [[ -z $DOMAIN || $DOMAIN =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || die "Invalid --domain: $DOMAIN"
  [[ -z $EMAIL || $EMAIL =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || die "Invalid --email"
  [[ -z $APP_ADMIN_EMAIL || $APP_ADMIN_EMAIL =~ ^[^@[:space:]]+@[^@[:space:]]+$ ]] || die "Invalid --admin-email"
  [[ -z $PUBLIC_URL || $PUBLIC_URL =~ ^https?://[A-Za-z0-9._-]+(:[0-9]+)?$ ]] \
    || die "Invalid --public-url (use http(s)://host[:port], no path): $PUBLIC_URL"
  [[ $BRANCH =~ ^[A-Za-z0-9._/-]+$ ]] || die "Invalid --branch"
  [[ $REPO =~ ^(https?|ssh|git)://[^[:space:]]+$ || $REPO =~ ^git@[^[:space:]]+$ ]] || die "Invalid --repo"
  [[ $ADMIN_USER =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "Invalid --admin-user"
  [[ $BACKUP_KEEP =~ ^[0-9]+$ && $BACKUP_KEEP -ge 1 ]] || die "--backup-keep must be a positive integer"
  [[ $SOURCE == git || $SOURCE == local ]] || die "--source must be 'git' or 'local'"
  [[ -z $GIT_TOKEN || $GIT_TOKEN =~ ^[A-Za-z0-9_.-]+$ ]] || die "--git-token has unexpected characters"
  [[ -z $TS_AUTHKEY || $TS_AUTHKEY =~ ^[A-Za-z0-9_-]+$ ]] || die "--tailscale-authkey has unexpected characters"
  if [[ -n $TIMEZONE ]]; then
    [[ $TIMEZONE =~ ^[A-Za-z0-9_+/-]+$ && -f /usr/share/zoneinfo/$TIMEZONE ]] || die "Unknown --timezone: $TIMEZONE"
  fi
  [[ $APP_ADMIN_USER =~ ^[A-Za-z0-9._@-]{3,64}$ ]] || die "Invalid --app-admin-user"
  [[ -z $APP_ADMIN_PASSWORD || ${#APP_ADMIN_PASSWORD} -ge 8 ]] || die "SUNSEA_ADMIN_PASSWORD must be at least 8 characters"
  [[ -z $SMTP_PORT || $SMTP_PORT =~ ^[0-9]{1,5}$ ]] || die "Invalid --smtp-port"
  [[ -z $SMTP_ENC || $SMTP_ENC == SSL || $SMTP_ENC == TLS ]] || die "--smtp-encryption must be SSL or TLS"
  [[ -z $IK_URL || $IK_URL =~ ^https?://[^[:space:]]+$ ]] || die "Invalid --imagekit-url"
  if [[ -n $EMAIL && -z $DOMAIN ]]; then warn "--email without --domain is ignored (Let's Encrypt needs a domain)"; fi
  if [[ $SELF_SIGNED -eq 1 && -n $DOMAIN && -n $EMAIL ]]; then
    warn "--self-signed given together with --domain/--email: using the self-signed certificate"
  fi
}

# =============================================================================
# SSH key validation / collection
# =============================================================================
is_pubkey() {
  [[ $1 =~ ^(ssh-ed25519|ssh-rsa|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)\ [A-Za-z0-9+/=]+(\ [^[:cntrl:]]*)?$ ]]
}

collect_ssh_keys() { # validates --ssh-key values, fetches --ssh-key-url
  local k valid=() line body
  for k in "${SSH_KEYS[@]}"; do
    is_pubkey "$k" || die "--ssh-key is not a valid OpenSSH public key"
    valid+=("$k")
  done
  if [[ -n $SSH_KEY_URL ]]; then
    [[ $SSH_KEY_URL =~ ^https://[^[:space:]]+$ ]] || die "--ssh-key-url must be https://"
    body=$(retry 3 curl -fsSL --max-time 20 "$SSH_KEY_URL") || die "Could not fetch $SSH_KEY_URL"
    while IFS= read -r line; do
      line=${line%$'\r'}
      if is_pubkey "$line"; then valid+=("$line"); fi
    done <<<"$body"
    [[ ${#valid[@]} -gt 0 ]] || die "No valid public keys found at $SSH_KEY_URL"
  fi
  SSH_KEYS=("${valid[@]}")
}

admin_has_keys() {
  local f
  f="$(getent passwd "$ADMIN_USER" | cut -d: -f6)/.ssh/authorized_keys"
  [[ -s $f ]] && grep -Eq '^(ssh-|ecdsa-|sk-)' "$f"
}

# =============================================================================
# Interactive prompts (read from /dev/tty so `curl | bash` works)
# =============================================================================
tty_available() { { : </dev/tty; } 2>/dev/null; }

ask() { # ask <prompt> <default> -> echoes answer
  local prompt=$1 def=$2 ans=""
  printf '%s' "$prompt${def:+ [$def]}: " >/dev/tty
  IFS= read -r ans </dev/tty || true
  printf '%s' "${ans:-$def}"
}

confirm() { # confirm <prompt> <default y|n>
  local prompt=$1 def=$2 ans
  ans=$(ask "$prompt ($([[ $def == y ]] && echo 'Y/n' || echo 'y/N'))" "")
  ans=${ans:-$def}
  [[ $ans =~ ^[Yy] ]]
}

# =============================================================================
# Interactive wizard (whiptail, with a plain read/echo fallback)
# All prompts talk to /dev/tty so `curl | sudo bash` works.
# =============================================================================
json_str() { # JSON-escape a string (quotes included)
  local s=$1
  s=${s//\\/\\\\}
  s=${s//\"/\\\"}
  s=${s//$'\n'/\\n}
  s=${s//$'\r'/\\r}
  s=${s//$'\t'/\\t}
  printf '"%s"' "$s"
}

# adm_call <json> : run the account helper as the app user from backend/ (stdin carries secrets)
adm_call() {
  (
    cd "$APP_DIR/backend"
    printf '%s' "$1" | runuser -u "$APP_USER" -- env HOME="$DATA_DIR" node "$APP_DIR/deploy/sunsea-admin.cjs"
  )
}

ui_init() {
  UI_MODE=plain
  if [[ $INTERACTIVE -ne 1 || $FORCE_PLAIN -eq 1 ]]; then return 0; fi
  export TERM=${TERM:-linux}
  if [[ $TERM == dumb ]]; then return 0; fi
  if ! have whiptail; then apt_install whiptail >/dev/null 2>&1 || true; fi
  if have whiptail; then UI_MODE=whiptail; fi
  return 0
}

# whiptail draws on stdout (tty) and answers on stderr; swap so $(...) captures the answer.
wt() { whiptail "$@" 3>&1 1>/dev/tty 2>&3 </dev/tty; }

ui_msg() { # title text
  if [[ $UI_MODE == whiptail ]]; then
    wt --title "$1" --msgbox "$2" 22 78 || true
  else
    printf '\n== %s ==\n%s\n' "$1" "$2" >/dev/tty
  fi
}

ui_input() { # title prompt default -> answer (Cancel/ESC = keep default)
  local out
  if [[ $UI_MODE == whiptail ]]; then
    out=$(wt --title "$1" --inputbox "$2" 12 78 "$3") || out=$3
  else
    out=$(ask "$2" "$3")
  fi
  printf '%s' "$out"
}

ui_secret() { # title prompt -> answer; non-zero on cancel
  local ans=""
  if [[ $UI_MODE == whiptail ]]; then
    wt --title "$1" --passwordbox "$2" 12 78
  else
    printf '%s: ' "$2" >/dev/tty
    IFS= read -rs ans </dev/tty || return 1
    printf '\n' >/dev/tty
    printf '%s' "$ans"
  fi
}

ui_yesno() { # title prompt default(y|n) ; returns 0 for yes
  if [[ $UI_MODE == whiptail ]]; then
    local a=()
    if [[ $3 == n ]]; then a=(--defaultno); fi
    wt --title "$1" "${a[@]}" --yesno "$2" 14 78
  else
    confirm "$2" "$3"
  fi
}

ui_confirm_text() { # title text : scrollable yes/no
  if [[ $UI_MODE == whiptail ]]; then
    local nl h rows
    nl=$(printf '%s\n' "$2" | wc -l)
    rows=$(stty size </dev/tty 2>/dev/null | awk '{print $1}')
    h=$((nl + 7))
    [[ ${rows:-0} -ge 12 ]] || rows=26
    if [[ $h -gt $((rows - 1)) ]]; then
      wt --title "$1" --scrolltext --yes-button "Install" --no-button "Abort" --yesno "$2" $((rows - 1)) 80
    else
      wt --title "$1" --yes-button "Install" --no-button "Abort" --yesno "$2" "$h" 80
    fi
  else
    printf '\n== %s ==\n%s\n' "$1" "$2" >/dev/tty
    confirm "Proceed with installation" y
  fi
}

ui_menu() { # title prompt tag desc [tag desc ...] -> chosen tag; non-zero on cancel
  local title=$1 prompt=$2 n=0 ans i
  shift 2
  if [[ $UI_MODE == whiptail ]]; then
    n=$(($# / 2))
    wt --title "$title" --menu "$prompt" $((n + 8)) 78 "$n" "$@"
    return
  fi
  local tags=()
  printf '\n%s\n' "$prompt" >/dev/tty
  while [[ $# -gt 1 ]]; do
    n=$((n + 1))
    tags+=("$1")
    printf '  %d) %s\n' "$n" "$2" >/dev/tty
    shift 2
  done
  ans=$(ask "Choose" 1)
  if ! [[ $ans =~ ^[0-9]+$ ]] || [[ $ans -lt 1 || $ans -gt $n ]]; then ans=1; fi
  i=$((ans - 1))
  printf '%s' "${tags[$i]}"
}

# ui_input_re <title> <prompt> <default> <regex> <allow-empty 0|1> <error>
ui_input_re() {
  local v
  while true; do
    v=$(ui_input "$1" "$2" "$3")
    if [[ -z $v && $5 -eq 1 ]]; then break; fi
    if [[ $v =~ $4 ]]; then break; fi
    ui_msg "$1" "$6"
    if [[ -z $v ]] && ui_yesno "$1" "No value given. Abort the installation?" n; then
      die "Aborted by operator"
    fi
  done
  printf '%s' "$v"
}

# ui_new_password <title> <who> : sets WIZ_PW ("" => caller generates a random one)
WIZ_PW=""
ui_new_password() {
  local p1 p2
  WIZ_PW=""
  if ui_yesno "$1" "Generate a random password for $2? (recommended)" y; then return 0; fi
  while true; do
    p1=$(ui_secret "$1" "Password for $2 (min 8 characters):") || return 0
    p2=$(ui_secret "$1" "Repeat the password:") || return 0
    if [[ ${#p1} -lt 8 ]]; then ui_msg "$1" "The password must be at least 8 characters."; continue; fi
    if [[ $p1 != "$p2" ]]; then ui_msg "$1" "The passwords do not match."; continue; fi
    WIZ_PW=$p1
    return 0
  done
}

detect_existing_admin() { # EXISTING_ADMIN=1 if the DB already holds an admin (re-run)
  EXISTING_ADMIN=0
  if [[ ! -f $ENV_FILE ]] || ! have psql; then return 0; fi
  local url n
  url=$(env_get DATABASE_URL "$ENV_FILE")
  if [[ $url =~ ^postgres(ql)?://([^:@/]+):([^@]*)@([^:/?]+)(:([0-9]+))?/([^?]+) ]]; then
    n=$(PGPASSWORD="${BASH_REMATCH[3]}" psql -X -h "${BASH_REMATCH[4]}" -p "${BASH_REMATCH[6]:-5432}" \
      -U "${BASH_REMATCH[2]}" -d "${BASH_REMATCH[7]}" -tAc 'select count(*) from admins' 2>/dev/null) || n=0
    if [[ ${n:-0} -gt 0 ]]; then EXISTING_ADMIN=1; fi
  fi
  return 0
}

wizard_roles() { # prints "code<TAB>name<TAB>status" lines
  local out=""
  if [[ $EXISTING_ADMIN -eq 1 && -d $APP_DIR/backend/node_modules ]]; then
    out=$(adm_call '{"action":"roles","out":"tsv"}' 2>/dev/null) || out=""
  fi
  if [[ -z $out ]]; then out=$'ROLE_ADMIN\tSuper Admin\tactive'; fi
  printf '%s\n' "$out"
}

wiz_welcome() {
  local pretty mem_mb free_mb
  pretty=$(os_field PRETTY_NAME)
  mem_mb=$(awk '/MemTotal/{printf "%d", $2/1024}' /proc/meminfo)
  free_mb=$(df -Pm /opt | awk 'NR==2{print $4}')
  ui_msg "SUNSEA ERP installer v$INSTALLER_VERSION" "Welcome. This wizard sets up SUNSEA ERP on this server.

Preflight results:
  OS            : $pretty
  Architecture  : $(dpkg --print-architecture)
  RAM / disk    : ${mem_mb} MB / ${free_mb} MB free
  Server IP     : $PRIMARY_IP
  Mode          : $([[ $FIRST_INSTALL -eq 1 ]] && echo 'first install' || echo 'upgrade / re-run (secrets and data are kept)')

Every screen has defaults: press Enter to accept, Cancel/Esc to skip. Nothing is changed until you confirm the summary."
}

wiz_site() {
  if [[ -n $DOMAIN || $PUBLIC_URL_EXPLICIT -eq 1 || $SELF_SIGNED -eq 1 ]]; then return 0; fi
  local choice
  choice=$(ui_menu "Public address" "How will users reach SUNSEA?" \
    http "Plain HTTP on the server IP ($PRIMARY_IP)" \
    letsencrypt "Domain name + free Let's Encrypt HTTPS" \
    selfsigned "Self-signed HTTPS (LAN only, browser warning)" \
    url "Custom public URL (behind another proxy/tunnel)") || choice=http
  case "$choice" in
    letsencrypt)
      DOMAIN=$(ui_input_re "Domain" "Domain name (its DNS A record must already point to $PRIMARY_IP):" "" \
        '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$' 0 "Enter a valid domain name, e.g. erp.example.com")
      EMAIL=$(ui_input_re "Let's Encrypt" "Contact email for certificate notices:" "" \
        '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' 0 "Enter a valid email address")
      ;;
    selfsigned)
      SELF_SIGNED=1
      DOMAIN=$(ui_input_re "Self-signed HTTPS" "Optional host name for the certificate (blank = use IP $PRIMARY_IP):" "" \
        '^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$' 1 "Enter a valid host name or leave empty")
      ;;
    url)
      PUBLIC_URL=$(ui_input_re "Custom URL" "Public URL (http(s)://host[:port], no path):" "" \
        '^https?://[A-Za-z0-9._-]+(:[0-9]+)?$' 0 "Use the form https://host or http://host:port")
      PUBLIC_URL_EXPLICIT=1
      ;;
  esac
}

wiz_admin() {
  local u e n
  if [[ $EXISTING_ADMIN -eq 1 ]]; then
    if ui_yesno "Administrator" "An administrator already exists in the database.
Update its username / email / name / password now?" n; then
      ADMIN_UPDATE=1
      ADMIN_NEW_USER=$(ui_input_re "Administrator" "New username (blank = unchanged):" "" '^[A-Za-z0-9._@-]{3,64}$' 1 "3-64 characters: letters, digits . _ @ -")
      ADMIN_NEW_EMAIL=$(ui_input_re "Administrator" "New email (blank = unchanged):" "" '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' 1 "Enter a valid email")
      ADMIN_NEW_FULLNAME=$(ui_input "Administrator" "New full name (blank = unchanged):" "")
      if ui_yesno "Administrator" "Change the password too?" n; then
        ui_new_password "Administrator password" "the administrator"
        ADMIN_NEW_PASSWORD=$WIZ_PW
        if [[ -z $ADMIN_NEW_PASSWORD ]]; then ADMIN_NEW_PASSWORD=$(rand_alnum 20); fi
      fi
    fi
    return 0
  fi
  u=$(ui_input_re "Administrator account" "Username of the ERP super administrator:" "$APP_ADMIN_USER" \
    '^[A-Za-z0-9._@-]{3,64}$' 0 "3-64 characters: letters, digits . _ @ -")
  e=$(ui_input_re "Administrator account" "Email of the administrator:" \
    "${APP_ADMIN_EMAIL:-admin@${DOMAIN:-sunsea.local}}" '^[^@[:space:]]+@[^@[:space:]]+$' 0 "Enter a valid email")
  n=$(ui_input "Administrator account" "Full name (shown in the app):" "$APP_ADMIN_FULLNAME")
  APP_ADMIN_USER=$u APP_ADMIN_EMAIL=$e APP_ADMIN_FULLNAME=${n:-$APP_ADMIN_FULLNAME}
  if [[ -z $APP_ADMIN_PASSWORD ]]; then
    ui_new_password "Administrator password" "$u"
    APP_ADMIN_PASSWORD=$WIZ_PW
  fi
  return 0
}

wiz_users() {
  if ! ui_yesno "Additional users" "Create additional login users now?

Roles other than Super Admin are created inside the app (Settings > Roles).
You can add users at any time later with: sunsea users add" n; then return 0; fi
  local u e n role pw code name st args
  while true; do
    u=$(ui_input_re "New user" "Username:" "" '^[A-Za-z0-9._@-]{3,64}$' 0 "3-64 characters: letters, digits . _ @ -")
    e=$(ui_input_re "New user" "Email (optional):" "" '^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$' 1 "Enter a valid email or leave empty")
    n=$(ui_input "New user" "Full name:" "$u")
    args=()
    while IFS=$'\t' read -r code name st; do
      if [[ $st == active ]]; then args+=("$code" "$name"); fi
    done < <(wizard_roles)
    role=$(ui_menu "New user" "Role for '$u':" "${args[@]}") || role=${args[0]}
    ui_new_password "Password for $u" "$u"
    pw=$WIZ_PW
    if [[ -z $pw ]]; then pw=$(rand_alnum 16); fi
    PENDING_USERS+=("$u$SEP$e$SEP$n$SEP$role$SEP$pw")
    if ! ui_yesno "Additional users" "Add another user?" n; then break; fi
  done
}

wiz_integrations() {
  if [[ -z $SMTP_HOST ]] && ui_yesno "Email (SMTP)" "Configure outgoing email (SMTP) now?
Used for welcome emails and password resets. You can do it later with: sunsea smtp" n; then
    SMTP_HOST=$(ui_input_re "SMTP" "SMTP host:" "" '^[A-Za-z0-9._-]+$' 0 "Enter a host name")
    SMTP_PORT=$(ui_input_re "SMTP" "SMTP port (the app switches 587 to 465/SSL automatically):" "465" '^[0-9]{1,5}$' 0 "Enter a port number")
    SMTP_USER=$(ui_input "SMTP" "SMTP username:" "")
    local p
    p=$(ui_secret "SMTP" "SMTP password:") || p=""
    if [[ -n $p ]]; then SMTP_PASS=$p; fi
    SMTP_FROM=$(ui_input "SMTP" "From address:" "$SMTP_USER")
    SMTP_FROM_NAME=$(ui_input "SMTP" "From name:" "SUNSEA")
    SMTP_ENC=$(ui_menu "SMTP" "Encryption:" SSL "SSL / implicit TLS (port 465)" TLS "TLS / STARTTLS") || SMTP_ENC=SSL
  fi
  if [[ -z $IK_PUBLIC ]] && ui_yesno "Image storage (advanced)" "Images and uploads are stored locally on this server (included in backups).

Advanced: use ImageKit cloud storage instead?" n; then
    IK_PUBLIC=$(ui_input "ImageKit" "Public key:" "")
    local k
    k=$(ui_secret "ImageKit" "Private key:") || k=""
    if [[ -n $k ]]; then IK_PRIVATE=$k; fi
    IK_URL=$(ui_input_re "ImageKit" "URL endpoint (https://ik.imagekit.io/<id>):" "" '^https?://[^[:space:]]+$' 0 "Enter a URL")
  fi
  if [[ -z $TIMEZONE ]]; then
    local cur tz
    cur=$(timedatectl show -p Timezone --value 2>/dev/null || echo UTC)
    tz=$(ui_input "Timezone" "Server timezone (e.g. Asia/Kolkata):" "$cur")
    if [[ $tz != "$cur" && $tz =~ ^[A-Za-z0-9_+/-]+$ && -f /usr/share/zoneinfo/$tz ]]; then
      TIMEZONE=$tz
    elif [[ $tz != "$cur" ]]; then
      ui_msg "Timezone" "Unknown timezone '$tz'; keeping $cur."
    fi
  fi
}

wiz_remote() {
  ADMIN_USER=$(ui_input_re "Remote support" "Linux admin user to create for remote support (sudo, key/Tailscale login only):" "$ADMIN_USER" \
    '^[a-z_][a-z0-9_-]{0,31}$' 0 "Lowercase letters, digits, - and _ ; max 32 chars")
  if [[ ${#SSH_KEYS[@]} -eq 0 && -z $SSH_KEY_URL ]] && ! admin_has_keys; then
    local choice k gh
    while true; do
      choice=$(ui_menu "SSH key" "Add an SSH public key for '$ADMIN_USER'?" \
        skip "Skip (no SSH key now)" \
        paste "Paste a public key" \
        github "Fetch keys from a GitHub username") || choice=skip
      case "$choice" in
        paste)
          k=$(ui_input "SSH key" "Paste the public key (ssh-ed25519 AAAA... comment):" "")
          if is_pubkey "$k"; then SSH_KEYS+=("$k"); else ui_msg "SSH key" "That is not a valid OpenSSH public key."; continue; fi
          ;;
        github)
          gh=$(ui_input_re "SSH key" "GitHub username (keys from https://github.com/<user>.keys):" "" '^[A-Za-z0-9-]{1,39}$' 0 "Enter a GitHub username")
          SSH_KEY_URL="https://github.com/$gh.keys"
          ;;
      esac
      if [[ $choice == skip ]] || ! ui_yesno "SSH key" "Add another key?" n; then break; fi
    done
  fi
  if [[ $HARDEN_SSH -eq 0 ]] && { [[ ${#SSH_KEYS[@]} -gt 0 || -n $SSH_KEY_URL ]] || admin_has_keys; }; then
    if ui_yesno "Harden SSH" "Disable SSH password login and root login?

Only do this if you have verified that key login works for '$ADMIN_USER'." n; then HARDEN_SSH=1; fi
  fi
  if [[ -z $TS_AUTHKEY ]] && ui_yesno "Tailscale" "Join this server to your Tailscale network (recommended behind client NAT)?
You need an auth key from https://login.tailscale.com/admin/settings/keys" n; then
    TS_AUTHKEY=$(ui_secret "Tailscale" "Tailscale auth key (tskey-...):") || TS_AUTHKEY=""
    if [[ -n $TS_AUTHKEY && ! $TS_AUTHKEY =~ ^[A-Za-z0-9_-]+$ ]]; then
      ui_msg "Tailscale" "That key contains unexpected characters; Tailscale skipped."
      TS_AUTHKEY=""
    fi
  fi
}

wiz_backup() {
  BACKUP_KEEP=$(ui_input_re "Backups" "Keep daily backups for how many days?" "$BACKUP_KEEP" '^[1-9][0-9]*$' 0 "Enter a positive number")
}

wiz_summary_text() {
  local e u
  printf 'Public URL      : %s  (TLS: %s)\n' "$PUBLIC_URL" "$TLS_MODE"
  if [[ $EXISTING_ADMIN -eq 1 ]]; then
    local upd=""
    if [[ $ADMIN_UPDATE -eq 1 ]]; then
      upd=" (will be updated: user=${ADMIN_NEW_USER:-unchanged} email=${ADMIN_NEW_EMAIL:-unchanged} password=$([[ -n $ADMIN_NEW_PASSWORD ]] && echo set || echo unchanged))"
    fi
    printf 'ERP admin       : existing%s\n' "$upd"
  else
    printf 'ERP admin       : %s <%s>\n' "$APP_ADMIN_USER" "${APP_ADMIN_EMAIL:-admin@${DOMAIN:-sunsea.local}}"
    printf 'Admin name      : %s\n' "$APP_ADMIN_FULLNAME"
    printf 'Admin password  : %s\n' "$([[ -n $APP_ADMIN_PASSWORD ]] && echo '********' || echo 'random (shown at the end)')"
  fi
  for e in "${PENDING_USERS[@]}"; do
    IFS=$SEP read -r u _ _ role _ <<<"$e"
    printf 'Extra user      : %s (role %s)\n' "$u" "$role"
    printf 'Extra password  : ********\n'
  done
  if [[ -n $SMTP_HOST ]]; then
    printf 'SMTP            : %s:%s\n' "$SMTP_HOST" "${SMTP_PORT:-465}"
    printf 'SMTP user/pass  : %s / %s\n' "${SMTP_USER:-none}" "$([[ -n $SMTP_PASS ]] && echo '********' || echo none)"
  else
    printf 'SMTP            : not configured\n'
  fi
  printf 'Image storage   : %s\n' "$([[ -n $IK_PUBLIC ]] && echo "ImageKit (${IK_URL:-no endpoint})" || echo "local ($UPLOADS_DIR)")"
  printf 'Timezone        : %s\n' "${TIMEZONE:-keep current}"
  printf 'Support user    : %s (keys: %d)\n' "$ADMIN_USER" "${#SSH_KEYS[@]}"
  if [[ -n $SSH_KEY_URL ]]; then printf 'SSH key URL     : %s\n' "$SSH_KEY_URL"; fi
  printf 'Harden SSH      : %s\n' "$([[ $HARDEN_SSH -eq 1 ]] && echo yes || echo no)"
  printf 'Tailscale       : %s\n' "$([[ -n $TS_AUTHKEY ]] && echo 'yes (key hidden)' || echo no)"
  printf 'Backups         : daily, keep %s days\n' "$BACKUP_KEEP"
  printf 'Firewall        : %s\n' "$([[ $SKIP_FIREWALL -eq 1 ]] && echo skipped || echo "ufw: SSH ($(ssh_ports)), 80, 443")"
  printf 'Source          : %s\n' "$([[ $SOURCE == local ]] && echo "local checkout $LOCAL_ROOT" || echo "$REPO @ $BRANCH")"
  printf 'Mode            : %s\n' "$([[ $FIRST_INSTALL -eq 1 ]] && echo 'first install' || echo 'upgrade (secrets/data kept)')"
}

run_wizard() {
  if [[ $INTERACTIVE -ne 1 ]]; then return 0; fi
  detect_existing_admin
  ui_init
  wiz_welcome
  wiz_site
  wiz_admin
  wiz_users
  wiz_integrations
  wiz_remote
  wiz_backup
  if [[ -n ${LOCAL_ROOT:-} && $SOURCE == git ]]; then
    if ui_yesno "Source" "Deploy THIS checkout ($LOCAL_ROOT) instead of cloning $REPO?" n; then SOURCE=local; fi
  fi
}

wiz_final_confirm() { # after URL/TLS are computed
  if [[ $INTERACTIVE -ne 1 ]]; then return 0; fi
  ui_confirm_text "Summary - nothing has been changed yet" "$(wiz_summary_text)" || die "Aborted by operator"
}

# ---- accounts created through the helper once the backend has started ---------
post_start_accounts() {
  local e u em nm role pw res
  if [[ $BACKEND_OK -ne 1 ]]; then
    if [[ ${#PENDING_USERS[@]} -gt 0 || $ADMIN_UPDATE -eq 1 ]]; then
      warn "Backend is not healthy: account changes were NOT applied. Re-run the installer or use 'sunsea users add' / 'sunsea reset-admin-password'."
    fi
    return 0
  fi
  if [[ $FIRST_INSTALL -eq 1 && -n $APP_ADMIN_FULLNAME && $APP_ADMIN_FULLNAME != "Super Admin" ]]; then
    adm_call "{\"action\":\"update-admin\",\"out\":\"text\",\"fullName\":$(json_str "$APP_ADMIN_FULLNAME")}" || warn "could not set the admin full name"
  fi
  if [[ $ADMIN_UPDATE -eq 1 ]]; then
    if res=$(adm_call "{\"action\":\"update-admin\",\"out\":\"text\",\"newUsername\":$(json_str "$ADMIN_NEW_USER"),\"email\":$(json_str "$ADMIN_NEW_EMAIL"),\"fullName\":$(json_str "$ADMIN_NEW_FULLNAME"),\"password\":$(json_str "$ADMIN_NEW_PASSWORD")}"); then
      log "$res"
      # keep backend.env consistent (used only if the DB is ever re-created)
      if [[ -n $ADMIN_NEW_USER ]]; then env_set ADMIN_USERNAME "$ADMIN_NEW_USER" "$ENV_FILE"; fi
      if [[ -n $ADMIN_NEW_EMAIL ]]; then env_set ADMIN_EMAIL "$ADMIN_NEW_EMAIL" "$ENV_FILE"; fi
      if [[ -n $ADMIN_NEW_PASSWORD ]]; then
        env_set ADMIN_PASSWORD "$ADMIN_NEW_PASSWORD" "$ENV_FILE"
        CREATED_USERS+=("ERP admin (updated)$SEP${ADMIN_NEW_USER:-unchanged}$SEP$ADMIN_NEW_PASSWORD")
      fi
    else
      warn "Administrator update failed (see message above)"
    fi
  fi
  for e in "${PENDING_USERS[@]}"; do
    IFS=$SEP read -r u em nm role pw <<<"$e"
    if res=$(adm_call "{\"action\":\"add\",\"out\":\"text\",\"username\":$(json_str "$u"),\"email\":$(json_str "$em"),\"fullName\":$(json_str "$nm"),\"role\":$(json_str "$role"),\"password\":$(json_str "$pw")}"); then
      log "$res"
      CREATED_USERS+=("user ($role)$SEP$u$SEP$pw")
    else
      warn "Could not create user '$u' (see message above); add it later with: sunsea users add"
    fi
  done
  return 0
}

# =============================================================================
# Preflight
# =============================================================================
detect_local_checkout() {
  local src=${BASH_SOURCE[0]:-} dir top
  if [[ -n $src && -f $src ]]; then
    dir=$(cd "$(dirname "$src")" && pwd)
    top=$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null) || top=""
    if [[ -n $top && -d $top/backend && -d $top/frontend ]]; then LOCAL_ROOT=$top; fi
  fi
}

check_harden() { # after the wizard + key collection, before any change
  if [[ $HARDEN_SSH -eq 1 && ${#SSH_KEYS[@]} -eq 0 ]] && ! admin_has_keys; then
    die "--harden-ssh refused: no SSH key supplied (--ssh-key/--ssh-key-url) and none installed for '$ADMIN_USER'. This would lock you out."
  fi
}

preflight() {
  [[ $EUID -eq 0 ]] || die "Must run as root (use: sudo bash install.sh ...)"
  [[ -d /run/systemd/system ]] || die "systemd is required"

  local id="" ver="" arch free_mb
  if [[ -r /etc/os-release ]]; then
    id=$(os_field ID)
    ver=$(os_field VERSION_ID)
    ver=${ver:-0}
  fi
  if [[ $id != debian || ${ver%%.*} -lt 12 ]]; then
    warn "Unsupported OS '${id:-unknown} ${ver:-?}'. Tested on Debian 12/13 only."
    if [[ $ASSUME_YES -ne 1 ]]; then
      if [[ $INTERACTIVE -eq 1 ]]; then
        ui_init
        ui_yesno "Unsupported operating system" "Unsupported OS '${id:-unknown} ${ver:-?}' (tested on Debian 12/13 only; Ubuntu's chromium is a snap and will not work for PDFs).${NL}${NL}Continue anyway?" n || die "Aborted: unsupported OS"
      else
        die "Re-run with --yes to continue on an unsupported OS (Ubuntu's chromium is a snap and will not work for PDFs)"
      fi
    fi
  fi

  arch=$(dpkg --print-architecture)
  case "$arch" in amd64 | arm64) ;; *) die "Unsupported architecture: $arch (need amd64/arm64)" ;; esac

  free_mb=$(df -Pm /opt 2>/dev/null | awk 'NR==2{print $4}')
  [[ ${free_mb:-0} -ge 2048 ]] || die "Need at least 2 GB free disk (have ${free_mb:-0} MB)"

  if ! curl -sS -o /dev/null --max-time 15 https://github.com 2>/dev/null; then
    warn "Cannot reach https://github.com - cloning/NodeSource may fail"
  fi

  if [[ $SOURCE == local && -z $LOCAL_ROOT ]]; then
    die "--source local needs install.sh to be run from inside a checkout (not via curl)"
  fi
  if [[ -f $ENV_FILE ]]; then FIRST_INSTALL=0; else FIRST_INSTALL=1; fi
  PRIMARY_IP=$(primary_ip)
}

compute_tls_and_url() {
  if [[ $SELF_SIGNED -eq 1 ]]; then
    TLS_MODE=selfsigned
  elif [[ -n $DOMAIN && -n $EMAIL ]]; then
    TLS_MODE=letsencrypt
  else
    TLS_MODE=none
  fi
  if [[ $PUBLIC_URL_EXPLICIT -ne 1 ]]; then
    local scheme=http host=${DOMAIN:-$PRIMARY_IP}
    if [[ $TLS_MODE != none ]]; then scheme=https; fi
    PUBLIC_URL="$scheme://$host"
  fi
}

url_host() { local h=${PUBLIC_URL#*://}; h=${h%%/*}; printf '%s' "${h%%:*}"; }
is_ip() { [[ $1 =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; }

print_plan() {
  local mem_mb
  mem_mb=$(awk '/MemTotal/{printf "%d", $2/1024}' /proc/meminfo)
  cat <<EOF

================ SUNSEA ERP installation plan ================
  Mode           : $([[ $FIRST_INSTALL -eq 1 ]] && echo 'FIRST INSTALL' || echo 'UPGRADE / RE-RUN (secrets and data are kept)')
  Source         : $SOURCE $([[ $SOURCE == local ]] && echo "($LOCAL_ROOT)" || echo "($REPO @ $BRANCH)")
  Public URL     : $PUBLIC_URL    (TLS: $TLS_MODE)
  Server IP      : $PRIMARY_IP     RAM: ${mem_mb} MB
  App / config   : $APP_DIR  |  $CONF_DIR
  Admin (SSH)    : $ADMIN_USER  (keys to add: ${#SSH_KEYS[@]}$([[ -n $SSH_KEY_URL ]] && echo ' + url'))
  Harden SSH     : $([[ $HARDEN_SSH -eq 1 ]] && echo yes || echo no)
  Tailscale      : $([[ -n $TS_AUTHKEY ]] && echo yes || echo no)
  Firewall (ufw) : $([[ $SKIP_FIREWALL -eq 1 ]] && echo skipped || echo "enabled (SSH port(s): $(ssh_ports), 80, 443)")
  Timezone       : ${TIMEZONE:-keep current}
  Backups        : daily 02:30, keep $BACKUP_KEEP days
  Log file       : $LOG_FILE
===============================================================
EOF
}

# =============================================================================
# Step implementations
# =============================================================================
step_base_system() {
  export DEBIAN_FRONTEND=noninteractive
  apt_install ca-certificates curl gnupg openssl git build-essential python3 \
    rsync sudo iproute2 procps util-linux bsdextrautils logrotate
  if [[ -n $TIMEZONE ]]; then
    timedatectl set-timezone "$TIMEZONE"
    log "Timezone set to $TIMEZONE"
  fi
  apt_install chrony
  systemctl enable --now chrony >/dev/null 2>&1 || systemctl enable --now chronyd >/dev/null 2>&1 || warn "could not enable chrony"
  setup_swap
  setup_journald
  write_if_changed 644 root:root /etc/logrotate.d/sunsea-install <<'EOF' || true
/var/log/sunsea-install.log {
    weekly
    rotate 8
    compress
    missingok
    notifempty
}
EOF
}

setup_swap() {
  local mem_kb swap_kb
  mem_kb=$(awk '/MemTotal/{print $2}' /proc/meminfo)
  swap_kb=$(awk '/SwapTotal/{print $2}' /proc/meminfo)
  if [[ $mem_kb -lt $((3 * 1024 * 1024)) && $swap_kb -eq 0 ]]; then
    log "RAM < 3 GB and no swap: creating 2 GB /swapfile (builds can OOM otherwise)"
    if [[ ! -f /swapfile ]]; then
      fallocate -l 2G /swapfile 2>/dev/null || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none
      chmod 600 /swapfile
      mkswap /swapfile >/dev/null
    fi
    swapon /swapfile
    if ! grep -qs '^/swapfile ' /etc/fstab; then
      printf '/swapfile none swap sw 0 0\n' >>/etc/fstab
    fi
  else
    log "Swap/RAM OK (no swapfile needed)"
  fi
}

setup_journald() {
  mkdir -p /var/log/journal
  if write_if_changed 644 root:root /etc/systemd/journald.conf.d/sunsea.conf <<'EOF'; then
# Persistent logs so remote troubleshooting can see history across reboots.
[Journal]
Storage=persistent
SystemMaxUse=1G
EOF
    systemd-tmpfiles --create --prefix /var/log/journal || true
    systemctl restart systemd-journald
  fi
}

step_nodejs() {
  local cur=""
  if have node; then cur=$(node -p 'process.versions.node.split(".")[0]' 2>/dev/null || true); fi
  if [[ $cur == 22 ]]; then
    log "Node.js $(node -v) already installed"
    return 0
  fi
  install -d -m 755 /etc/apt/keyrings
  retry 3 curl -fsSL https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
    | gpg --dearmor --yes -o /etc/apt/keyrings/nodesource.gpg
  chmod 644 /etc/apt/keyrings/nodesource.gpg
  write_file 644 root:root /etc/apt/sources.list.d/nodesource.list <<'EOF'
deb [arch=amd64,arm64 signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_22.x nodistro main
EOF
  # Make sure NodeSource wins over Debian's own (older) nodejs package.
  write_file 644 root:root /etc/apt/preferences.d/nodesource <<'EOF'
Package: nodejs
Pin: origin deb.nodesource.com
Pin-Priority: 600
EOF
  APT_UPDATED=0
  apt_install nodejs
  log "Installed Node.js $(node -v), npm $(npm -v)"
}

step_postgres() {
  apt_install postgresql postgresql-client
  systemctl enable --now postgresql
  # Listen on localhost only (explicit, in case a distro default changes).
  local d changed=0
  for d in /etc/postgresql/*/main/conf.d; do
    [[ -d $d ]] || continue
    if write_if_changed 644 postgres:postgres "$d/sunsea.conf" <<'EOF'; then
# Managed by the SUNSEA installer
listen_addresses = 'localhost'
EOF
      changed=1
    fi
  done
  if [[ $changed -eq 1 ]]; then systemctl restart postgresql; fi

  local i ready=0
  for ((i = 0; i < 30; i++)); do
    if runuser -u postgres -- psql -X -tAc 'select 1' >/dev/null 2>&1; then ready=1; break; fi
    sleep 1
  done
  [[ $ready -eq 1 ]] || die "PostgreSQL did not become ready (check: journalctl -u postgresql)"

  # Reuse the password from an existing backend.env; otherwise generate one.
  DB_PASSWORD=""
  local existing
  existing=$(env_get DATABASE_URL "$ENV_FILE")
  if [[ $existing =~ ^postgres(ql)?://[^:@/]+:([^@]*)@ ]]; then DB_PASSWORD=${BASH_REMATCH[2]}; fi
  if [[ -z $DB_PASSWORD ]]; then DB_PASSWORD=$(rand_alnum 32); fi

  pg_admin() { runuser -u postgres -- psql -X -v ON_ERROR_STOP=1 -tA "$@"; }
  if [[ "$(pg_admin -c "SELECT 1 FROM pg_roles WHERE rolname='$DB_USER'")" == 1 ]]; then
    printf "ALTER ROLE %s WITH LOGIN PASSWORD '%s';\n" "$DB_USER" "$DB_PASSWORD" | pg_admin -f - >/dev/null
  else
    printf "CREATE ROLE %s WITH LOGIN PASSWORD '%s';\n" "$DB_USER" "$DB_PASSWORD" | pg_admin -f - >/dev/null
  fi
  if [[ "$(pg_admin -c "SELECT 1 FROM pg_database WHERE datname='$DB_NAME'")" != 1 ]]; then
    pg_admin -c "CREATE DATABASE $DB_NAME OWNER $DB_USER" >/dev/null
  fi
  PGPASSWORD="$DB_PASSWORD" psql -X -h 127.0.0.1 -U "$DB_USER" -d "$DB_NAME" -tAc 'select 1' >/dev/null \
    || die "Cannot log in to PostgreSQL as '$DB_USER' over TCP (pg_hba?)"
  log "PostgreSQL ready: database '$DB_NAME', role '$DB_USER' (password kept in $ENV_FILE)"
}

step_chromium() {
  apt_install chromium fonts-liberation fonts-noto-core fonts-noto-color-emoji
  [[ -x /usr/bin/chromium ]] || die "/usr/bin/chromium not found after install"
  log "Chromium: $(/usr/bin/chromium --version 2>/dev/null || echo installed)"
}

step_user_dirs() {
  if ! id "$APP_USER" >/dev/null 2>&1; then
    useradd --system --create-home --home-dir "$DATA_DIR" --shell /usr/sbin/nologin "$APP_USER"
  fi
  install -d -m 755 -o root -g root "$BASE_DIR" "$CONF_DIR"
  install -d -m 700 -o root -g root "$TLS_DIR" "$BACKUP_DIR"
  # DATA_DIR is only traversable (711) so nginx can reach uploads/ without listing the home dir.
  install -d -m 711 -o "$APP_USER" -g "$APP_USER" "$DATA_DIR"
  # Uploads are served straight from disk by nginx: world-readable (755/644), writable only by sunsea.
  install -d -m 755 -o "$APP_USER" -g "$APP_USER" "$UPLOADS_DIR" "$UPLOADS_DIR/products"
  find "$UPLOADS_DIR" -type d -exec chmod 755 {} + -o -type f -exec chmod 644 {} +
  install -d -m 755 -o "$APP_USER" -g "$APP_USER" "$APP_DIR" 2>/dev/null || true
  conf_set INSTALLED_VERSION "$INSTALLER_VERSION"
}

write_git_credentials() {
  [[ -n $GIT_TOKEN ]] || return 0
  local host=${REPO#*://}
  host=${host%%/*}
  host=${host##*@}
  (
    umask 077
    printf 'https://x-access-token:%s@%s\n' "$GIT_TOKEN" "$host" >"$CRED_FILE"
  )
  chmod 600 "$CRED_FILE"
  chown root:root "$CRED_FILE"
  log "Stored git credentials in $CRED_FILE (mode 600)"
}

sync_local_source() {
  local a b
  a=$(realpath "$LOCAL_ROOT")
  b=$(realpath -m "$APP_DIR")
  if [[ $a == "$b" ]]; then
    log "Local checkout is already $APP_DIR"
    return 0
  fi
  log "Copying local checkout $LOCAL_ROOT -> $APP_DIR"
  install -d -m 755 "$APP_DIR"
  # Excludes double as delete-protection: env files, deps, build output, uploads.
  rsync -a --delete \
    --exclude='node_modules' --exclude='dist' --exclude='.env' --exclude='.env.*' \
    --exclude='/backend/uploads' \
    "$LOCAL_ROOT"/ "$APP_DIR"/
}

step_fetch_source() {
  write_git_credentials
  local prev="" new=""
  if [[ $SOURCE == local ]]; then
    sync_local_source
  elif [[ -d $APP_DIR/.git ]]; then
    prev=$(git_cmd -C "$APP_DIR" rev-parse HEAD 2>/dev/null || true)
    git_cmd -C "$APP_DIR" remote set-url origin "$REPO"
    retry 3 git_cmd -C "$APP_DIR" fetch --prune origin "+refs/heads/$BRANCH:refs/remotes/origin/$BRANCH"
    git_cmd -C "$APP_DIR" checkout -f -B "$BRANCH" "origin/$BRANCH"
  else
    if [[ -d $APP_DIR && -n "$(ls -A "$APP_DIR" 2>/dev/null)" ]]; then
      die "$APP_DIR exists, is not empty and is not a git checkout"
    fi
    retry 3 git_cmd clone --branch "$BRANCH" "$REPO" "$APP_DIR"
  fi
  if [[ -f $CRED_FILE && -d $APP_DIR/.git ]]; then
    git_cmd -C "$APP_DIR" config credential.helper "store --file=$CRED_FILE"
  fi
  if [[ -d $APP_DIR/.git ]]; then
    new=$(git_cmd -C "$APP_DIR" rev-parse HEAD 2>/dev/null || true)
    if [[ -n $prev && $prev != "$new" ]]; then
      printf '%s\n' "$prev" >"$DATA_DIR/previous-commit"
      log "Recorded previous commit ${prev:0:8} for 'sunsea rollback'"
    fi
  fi
  [[ -d $APP_DIR/backend && -d $APP_DIR/frontend ]] || die "Source tree lacks backend/ or frontend/"
  [[ -f $APP_DIR/deploy/sunsea ]] || die "deploy/sunsea not found in the source (branch '$BRANCH' lacks the deploy/ directory)"
  link_persistent_paths
  chown -R "$APP_USER:$APP_USER" "$APP_DIR"
  chmod 755 "$BASE_DIR" "$APP_DIR"
  install -m 755 -o root -g root "$APP_DIR/deploy/sunsea" "$CLI_PATH"
  bash -n "$CLI_PATH" || die "Installed CLI has syntax errors"
  log "Installed CLI -> $CLI_PATH ($("$CLI_PATH" version 2>/dev/null | head -1 || true))"
}

link_persistent_paths() {
  local up="$APP_DIR/backend/uploads"
  if [[ -d $up && ! -L $up ]]; then
    cp -a "$up"/. "$UPLOADS_DIR"/ 2>/dev/null || true
    rm -rf "$up"
  fi
  ln -sfn "$UPLOADS_DIR" "$up"
  ln -sfn "$ENV_FILE" "$APP_DIR/backend/.env"
}

# ---- nginx / TLS ------------------------------------------------------------
write_nginx_snippet() {
  write_if_changed 644 root:root "$NGINX_SNIPPET" <<'EOF' || true
# Managed by the SUNSEA installer - overwritten on every run.
root /opt/sunsea/app/frontend/dist;
index index.html;
server_tokens off;
client_max_body_size 20m;

access_log /var/log/nginx/sunsea.access.log;
error_log  /var/log/nginx/sunsea.error.log;

gzip on;
gzip_vary on;
gzip_comp_level 5;
gzip_min_length 1024;
gzip_proxied any;
gzip_types text/plain text/css text/xml application/json application/javascript application/xml image/svg+xml;

# Hashed Vite assets: cache for a year.
location /assets/ {
    expires 1y;
    add_header Cache-Control "public, immutable";
    try_files $uri =404;
}

# index.html must never be cached so new builds are picked up.
location = /index.html {
    add_header Cache-Control "no-cache";
}

# Uploaded files are served directly from disk (read-only for nginx). No autoindex, no script
# execution (nginx never executes anything); nosniff + a locked-down CSP stop uploaded HTML/SVG from
# running script in the site's origin.
location ^~ /uploads/ {
    alias /var/lib/sunsea/uploads/;
    autoindex off;
    expires 30d;
    add_header Cache-Control "public";
    add_header X-Content-Type-Options "nosniff" always;
    add_header Content-Security-Policy "default-src 'none'; img-src 'self'; style-src 'unsafe-inline'; sandbox" always;
    try_files $uri =404;
}

# Backend: API and Socket.IO (websocket upgrade).
location ~ ^/(api|socket\.io)(/|$) {
    proxy_pass http://127.0.0.1:5000;
    proxy_http_version 1.1;
    proxy_set_header Host              $host;
    proxy_set_header X-Real-IP         $remote_addr;
    proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_set_header Upgrade           $http_upgrade;
    proxy_set_header Connection        $sunsea_connection_upgrade;
    proxy_read_timeout 3600s;
    proxy_send_timeout 3600s;
}

# SPA fallback.
location / {
    try_files $uri /index.html;
}
EOF
  write_if_changed 644 root:root /etc/nginx/conf.d/sunsea-map.conf <<'EOF' || true
# Managed by the SUNSEA installer
map $http_upgrade $sunsea_connection_upgrade {
    default upgrade;
    ''      close;
}
EOF
}

make_selfsigned_cert() {
  local host=$1 san
  if [[ -s $TLS_DIR/selfsigned.crt && -s $TLS_DIR/selfsigned.key ]]; then return 0; fi
  if is_ip "$host"; then san="IP:$host"; else san="DNS:$host"; fi
  openssl req -x509 -nodes -newkey rsa:2048 -days 825 \
    -keyout "$TLS_DIR/selfsigned.key" -out "$TLS_DIR/selfsigned.crt" \
    -subj "/CN=$host" -addext "subjectAltName=$san" 2>/dev/null
  chmod 600 "$TLS_DIR/selfsigned.key"
  log "Generated self-signed certificate for $host (825 days)"
}

nginx_site_content() { # nginx_site_content <server_name>
  local sname=$1 v6a="" v6b=""
  if [[ -f /proc/net/if_inet6 ]]; then
    v6a="    listen [::]:80 default_server;"
    v6b="    listen [::]:443 ssl default_server;"
  fi
  if [[ $TLS_MODE == selfsigned ]]; then
    cat <<EOF
# Managed by the SUNSEA installer (self-signed HTTPS). Shared config: $NGINX_SNIPPET
server {
    listen 80 default_server;
$v6a
    server_name $sname;
    return 301 https://\$host\$request_uri;
}
server {
    listen 443 ssl default_server;
$v6b
    server_name $sname;
    ssl_certificate     $TLS_DIR/selfsigned.crt;
    ssl_certificate_key $TLS_DIR/selfsigned.key;
    ssl_protocols TLSv1.2 TLSv1.3;
    include snippets/sunsea-app.conf;
}
EOF
  else
    cat <<EOF
# Managed by the SUNSEA installer. Shared config: $NGINX_SNIPPET
# (certbot may add TLS blocks to this file; the installer then leaves it alone)
server {
    listen 80 default_server;
$v6a
    server_name $sname;
    include snippets/sunsea-app.conf;
}
EOF
  fi
}

step_nginx_tls() {
  apt_install nginx
  local host sname
  host=$(url_host)
  sname=${DOMAIN:-_}
  if [[ $PUBLIC_URL_EXPLICIT -eq 1 ]] && ! is_ip "$host"; then sname=$host; fi
  write_nginx_snippet
  rm -f /etc/nginx/sites-enabled/default

  if [[ $TLS_MODE == selfsigned ]]; then make_selfsigned_cert "$host"; fi

  if [[ $TLS_MODE == letsencrypt ]] && grep -qs 'managed by Certbot' "$NGINX_SITE"; then
    log "Site file is certbot-managed; leaving it (updating server_name only)"
    sed -i -E "s/^([[:space:]]*server_name[[:space:]]+).*;/\1$sname;/" "$NGINX_SITE"
  else
    nginx_site_content "$sname" | write_file 644 root:root "$NGINX_SITE"
  fi
  ln -sfn "$NGINX_SITE" /etc/nginx/sites-enabled/sunsea
  nginx -t
  systemctl enable nginx >/dev/null 2>&1
  systemctl restart nginx

  if [[ $TLS_MODE == letsencrypt ]]; then setup_letsencrypt; fi
}

setup_letsencrypt() {
  apt_install certbot python3-certbot-nginx
  if [[ -s /etc/letsencrypt/live/$DOMAIN/fullchain.pem ]] && grep -qs 'managed by Certbot' "$NGINX_SITE"; then
    log "Let's Encrypt certificate for $DOMAIN already installed"
  elif certbot --nginx -d "$DOMAIN" --non-interactive --agree-tos -m "$EMAIL" \
    --redirect --keep-until-expiring; then
    log "Let's Encrypt certificate installed for $DOMAIN"
  else
    warn "certbot FAILED for $DOMAIN (does its DNS A record point to $PRIMARY_IP? is port 80 reachable?)"
    TLS_NOTE="HTTPS NOT enabled: certbot failed. Fix DNS/port 80 and re-run the installer (same flags)."
    TLS_MODE=none
    if [[ $PUBLIC_URL_EXPLICIT -ne 1 ]]; then PUBLIC_URL="http://$DOMAIN"; fi
  fi
  systemctl enable --now certbot.timer >/dev/null 2>&1 || warn "certbot.timer not available (check: systemctl list-timers)"
}

# ---- backend config ----------------------------------------------------------
step_backend_env() {
  local jwt admin_pw
  if [[ ! -f $ENV_FILE ]]; then
    install -m 640 -o root -g "$APP_USER" /dev/null "$ENV_FILE"
    {
      echo "# SUNSEA backend environment. Edit with: sunsea env edit"
      echo "# Managed keys are updated by the installer; your other keys are never touched."
    } >"$ENV_FILE"
  fi
  chown root:"$APP_USER" "$ENV_FILE"
  chmod 640 "$ENV_FILE"

  # Secrets: create once, never regenerate (JWT secret also derives the AES key
  # protecting stored WhatsApp tokens).
  jwt=$(env_get JWT_ACCESS_SECRET "$ENV_FILE")
  if [[ ${#jwt} -lt 32 ]]; then
    if [[ -n $jwt ]]; then warn "Existing JWT_ACCESS_SECRET is shorter than 32 chars; replacing it"; fi
    env_set JWT_ACCESS_SECRET "$(openssl rand -hex 32)" "$ENV_FILE"
  fi
  if ! env_has DATABASE_URL "$ENV_FILE"; then
    env_set DATABASE_URL "postgresql://$DB_USER:$DB_PASSWORD@127.0.0.1:5432/$DB_NAME" "$ENV_FILE"
  fi
  # Used by bootstrapAdmin.ts only when the DB has no admin yet (first start).
  if ! env_has ADMIN_PASSWORD "$ENV_FILE"; then
    admin_pw=${APP_ADMIN_PASSWORD:-$(rand_alnum 20)}
    env_set ADMIN_PASSWORD "$admin_pw" "$ENV_FILE"
    ADMIN_PASSWORD_GENERATED=$admin_pw
  fi
  if ! env_has ADMIN_USERNAME "$ENV_FILE"; then env_set ADMIN_USERNAME "$APP_ADMIN_USER" "$ENV_FILE"; fi
  if ! env_has ADMIN_EMAIL "$ENV_FILE"; then
    env_set ADMIN_EMAIL "${APP_ADMIN_EMAIL:-admin@${DOMAIN:-sunsea.local}}" "$ENV_FILE"
  fi
  if ! env_has MAX_SESSIONS_PER_USER "$ENV_FILE"; then env_set MAX_SESSIONS_PER_USER 5 "$ENV_FILE"; fi

  # Managed on every run.
  env_set NODE_ENV production "$ENV_FILE"
  env_set PORT "$APP_PORT" "$ENV_FILE"
  env_set FRONTEND_URL "$PUBLIC_URL" "$ENV_FILE"
  env_set BACKEND_URL "$PUBLIC_URL" "$ENV_FILE"
  env_set PUPPETEER_EXECUTABLE_PATH /usr/bin/chromium "$ENV_FILE"
  apply_storage_and_integrations

  if ! grep -q 'IMAGEKIT_PUBLIC_KEY' "$ENV_FILE"; then
    cat >>"$ENV_FILE" <<'EOF'

# ---- Optional integrations: uncomment and fill in, then `sunsea env edit` restarts the backend ----
# IMAGEKIT_PUBLIC_KEY=
# IMAGEKIT_PRIVATE_KEY=
# IMAGEKIT_URL_ENDPOINT=
# SMTP_HOST=
# SMTP_PORT=587
# SMTP_USER=
# SMTP_PASS=
# SMTP_FROM=
# FROM_NAME=SUNSEA
# SMTP_ENCRYPTION=tls
EOF
  fi
  ln -sfn "$ENV_FILE" "$APP_DIR/backend/.env"

  # Persist chosen options for the CLI and for re-runs.
  conf_set DOMAIN "$DOMAIN"
  conf_set EMAIL "$EMAIL"
  conf_set PUBLIC_URL "$PUBLIC_URL"
  conf_set PUBLIC_URL_EXPLICIT "$PUBLIC_URL_EXPLICIT"
  conf_set BRANCH "$BRANCH"
  conf_set REPO "$REPO"
  conf_set SOURCE "$SOURCE"
  conf_set ADMIN_USER "$ADMIN_USER"
  conf_set TLS_MODE "$TLS_MODE"
  conf_set SELF_SIGNED "$SELF_SIGNED"
  conf_set SKIP_FIREWALL "$SKIP_FIREWALL"
  conf_set BACKUP_KEEP "$BACKUP_KEEP"
  if [[ $FIRST_INSTALL -eq 1 ]]; then conf_set INSTALLED_AT "$(date -Is)"; fi
}

# Image storage defaults to local disk; ImageKit only when asked (or already in use).
# `sunsea imagekit` toggles STORAGE_DRIVER later. UPLOAD_DIR is always kept in sync.
apply_storage_and_integrations() {
  env_set UPLOAD_DIR "$UPLOADS_DIR" "$ENV_FILE"
  if [[ -n $IK_PUBLIC ]]; then env_set IMAGEKIT_PUBLIC_KEY "$IK_PUBLIC" "$ENV_FILE"; fi
  if [[ -n $IK_PRIVATE ]]; then env_set IMAGEKIT_PRIVATE_KEY "$IK_PRIVATE" "$ENV_FILE"; fi
  if [[ -n $IK_URL ]]; then env_set IMAGEKIT_URL_ENDPOINT "$IK_URL" "$ENV_FILE"; fi
  if [[ -n $IK_PUBLIC || -n $IK_PRIVATE ]]; then
    env_set STORAGE_DRIVER imagekit "$ENV_FILE"
  elif ! env_has STORAGE_DRIVER "$ENV_FILE"; then
    if env_has IMAGEKIT_PRIVATE_KEY "$ENV_FILE"; then env_set STORAGE_DRIVER imagekit "$ENV_FILE"; else env_set STORAGE_DRIVER local "$ENV_FILE"; fi
  fi
  if [[ -n $SMTP_HOST ]]; then env_set SMTP_HOST "$SMTP_HOST" "$ENV_FILE"; fi
  if [[ -n $SMTP_PORT ]]; then env_set SMTP_PORT "$SMTP_PORT" "$ENV_FILE"; fi
  if [[ -n $SMTP_USER ]]; then env_set SMTP_USER "$SMTP_USER" "$ENV_FILE"; fi
  if [[ -n $SMTP_PASS ]]; then env_set SMTP_PASS "$SMTP_PASS" "$ENV_FILE"; fi
  if [[ -n $SMTP_FROM ]]; then env_set SMTP_FROM "$SMTP_FROM" "$ENV_FILE"; fi
  if [[ -n $SMTP_FROM_NAME ]]; then env_set FROM_NAME "$SMTP_FROM_NAME" "$ENV_FILE"; fi
  if [[ -n $SMTP_ENC ]]; then env_set SMTP_ENCRYPTION "$SMTP_ENC" "$ENV_FILE"; fi
}

# ---- builds ------------------------------------------------------------------
step_build_backend() {
  as_app "$APP_DIR/backend" npm ci --no-audit --no-fund
  as_app "$APP_DIR/backend" ./node_modules/.bin/prisma generate
  as_app "$APP_DIR/backend" npm run build
  [[ -f $APP_DIR/backend/dist/server.js ]] || die "Backend build produced no dist/server.js"
}

step_build_frontend() {
  write_file 644 "$APP_USER:$APP_USER" "$APP_DIR/frontend/.env.production" <<EOF
# Generated by the SUNSEA installer / 'sunsea set-url'. Absolute URLs are required.
VITE_API_URL=$PUBLIC_URL/api
VITE_IMAGE_URL=$PUBLIC_URL
VITE_API_BASE_URL=$PUBLIC_URL/api
EOF
  as_app "$APP_DIR/frontend" npm ci --no-audit --no-fund
  as_app "$APP_DIR/frontend" npm run build
  [[ -f $APP_DIR/frontend/dist/index.html ]] || die "Frontend build produced no dist/index.html"
}

step_db_schema() {
  local dburl out rc=0
  dburl=$(env_get DATABASE_URL "$ENV_FILE")
  # No prisma/migrations exist, so schema is applied with `db push`.
  # Never auto-accept data loss.
  out=$(as_app "$APP_DIR/backend" env DATABASE_URL="$dburl" ./node_modules/.bin/prisma db push --skip-generate 2>&1) || rc=$?
  printf '%s\n' "$out"
  if [[ $rc -ne 0 ]]; then
    if grep -qiE 'data loss|accept-data-loss' <<<"$out"; then
      die "prisma db push would LOSE DATA. Nothing was changed. Take a backup, review the output above, then run: sunsea db-push --accept-data-loss"
    fi
    die "prisma db push failed (see output above)"
  fi
}

# ---- services ---------------------------------------------------------------
step_services() {
  write_if_changed 644 root:root /etc/systemd/system/sunsea-backend.service <<'EOF' || true
[Unit]
Description=SUNSEA ERP backend (Node.js)
Documentation=https://github.com/Kaizen-Infinities/sunsea
After=network-online.target postgresql.service
Wants=network-online.target postgresql.service
StartLimitIntervalSec=0

[Service]
Type=simple
User=sunsea
Group=sunsea
WorkingDirectory=/opt/sunsea/app/backend
EnvironmentFile=/etc/sunsea/backend.env
Environment=NODE_ENV=production
Environment=HOME=/var/lib/sunsea
UMask=0022
ExecStart=/usr/bin/node server.js
Restart=always
RestartSec=5
TimeoutStopSec=30
LimitNOFILE=65536
SyslogIdentifier=sunsea-backend

# Hardening (kept compatible with headless Chromium used for PDFs)
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
ProtectControlGroups=true
RestrictSUIDSGID=true
LockPersonality=true
ReadWritePaths=/var/lib/sunsea

[Install]
WantedBy=multi-user.target
EOF
  write_if_changed 644 root:root /etc/systemd/system/sunsea-backup.service <<'EOF' || true
[Unit]
Description=SUNSEA daily backup (database + uploads)
After=postgresql.service

[Service]
Type=oneshot
ExecStart=/usr/local/bin/sunsea backup
SyslogIdentifier=sunsea-backup
EOF
  write_if_changed 644 root:root /etc/systemd/system/sunsea-backup.timer <<'EOF' || true
[Unit]
Description=SUNSEA daily backup at 02:30

[Timer]
OnCalendar=*-*-* 02:30:00
Persistent=true

[Install]
WantedBy=timers.target
EOF
  write_if_changed 644 root:root /etc/systemd/system/sunsea-health.service <<'EOF' || true
[Unit]
Description=SUNSEA health watchdog (sunsea doctor --quiet)

[Service]
Type=oneshot
ExecStart=/usr/local/bin/sunsea doctor --quiet
# View history with: journalctl -t sunsea-health
SyslogIdentifier=sunsea-health
EOF
  write_if_changed 644 root:root /etc/systemd/system/sunsea-health.timer <<'EOF' || true
[Unit]
Description=SUNSEA health watchdog every 5 minutes

[Timer]
OnBootSec=3min
OnUnitActiveSec=5min
AccuracySec=30s

[Install]
WantedBy=timers.target
EOF
  write_file 755 root:root /etc/update-motd.d/90-sunsea <<'EOF'
#!/bin/sh
# SUNSEA status banner (installed by the SUNSEA installer)
[ -x /usr/local/bin/sunsea ] && /usr/local/bin/sunsea motd 2>/dev/null
exit 0
EOF
  systemctl daemon-reload
  systemctl enable sunsea-backend.service sunsea-backup.timer sunsea-health.timer >/dev/null 2>&1
  systemctl restart sunsea-backend.service
  systemctl start sunsea-backup.timer sunsea-health.timer

  log "Waiting for backend on 127.0.0.1:$APP_PORT/api (first start seeds permissions) ..."
  if wait_http "http://127.0.0.1:$APP_PORT/api" 120; then
    BACKEND_OK=1
    log "Backend is up"
  else
    warn "Backend did not answer within 120 s. Last log lines:"
    journalctl -u sunsea-backend -n 40 --no-pager || true
  fi
  post_start_accounts
  systemctl reload nginx || true
}

# ---- security ----------------------------------------------------------------
step_security() {
  # Debian netinst only installs sshd when "SSH server" is ticked in tasksel;
  # without it remote support (and the ufw SSH rule) would be useless.
  apt_install openssh-server fail2ban python3-systemd unattended-upgrades ufw
  systemctl enable --now ssh >/dev/null 2>&1 || warn "could not start the SSH server (check: systemctl status ssh)"
  local ports p
  ports=$(ssh_ports)

  write_if_changed 644 root:root /etc/apt/apt.conf.d/20auto-upgrades <<'EOF' || true
APT::Periodic::Update-Package-Lists "1";
APT::Periodic::Unattended-Upgrade "1";
EOF

  # fail2ban: sshd jail reading the journal (no rsyslog on minimal Debian).
  local jport=${ports// /,}
  jport=${jport%,}
  write_if_changed 644 root:root /etc/fail2ban/jail.d/sunsea.local <<EOF || true
[DEFAULT]
bantime  = 1h
findtime = 10m
maxretry = 5

[sshd]
enabled = true
backend = systemd
port    = $jport
EOF
  systemctl enable fail2ban >/dev/null 2>&1
  systemctl restart fail2ban || warn "fail2ban did not start (check: systemctl status fail2ban); continuing"

  if [[ $SKIP_FIREWALL -eq 1 ]]; then
    log "Skipping firewall (--skip-firewall)"
    return 0
  fi
  ufw default deny incoming >/dev/null
  ufw default allow outgoing >/dev/null
  for p in $ports; do ufw allow "$p/tcp" comment 'SSH' >/dev/null; done
  ufw allow 80/tcp comment 'HTTP' >/dev/null
  ufw allow 443/tcp comment 'HTTPS' >/dev/null
  ufw --force enable >/dev/null
  log "ufw enabled: SSH($ports), 80, 443; everything else denied"
}

install_admin_keys() {
  local home ak k
  if ! id "$ADMIN_USER" >/dev/null 2>&1; then
    useradd --create-home --shell /bin/bash --groups sudo "$ADMIN_USER"
    passwd -l "$ADMIN_USER" >/dev/null
    log "Created admin user '$ADMIN_USER' (password locked; key/Tailscale login only)"
  fi
  # Key-only account => passwordless sudo (a locked password could never satisfy sudo).
  local tmp
  tmp=$(mktemp)
  printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$ADMIN_USER" >"$tmp"
  visudo -cf "$tmp" >/dev/null || die "Generated sudoers entry is invalid"
  install -m 440 -o root -g root "$tmp" /etc/sudoers.d/90-sunsea-admin
  rm -f "$tmp"

  home=$(getent passwd "$ADMIN_USER" | cut -d: -f6)
  install -d -m 700 -o "$ADMIN_USER" -g "$ADMIN_USER" "$home/.ssh"
  ak="$home/.ssh/authorized_keys"
  touch "$ak"
  for k in "${SSH_KEYS[@]}"; do
    if ! grep -qxF "$k" "$ak"; then
      printf '%s\n' "$k" >>"$ak"
      SSH_KEYS_INSTALLED=$((SSH_KEYS_INSTALLED + 1))
    fi
  done
  chown "$ADMIN_USER:$ADMIN_USER" "$ak"
  chmod 600 "$ak"
  log "SSH keys added for $ADMIN_USER: $SSH_KEYS_INSTALLED new (total in file: $(grep -Ec '^(ssh-|ecdsa-|sk-)' "$ak" || true))"
}

harden_ssh() {
  admin_has_keys || die "Refusing to harden SSH: no key present for $ADMIN_USER"
  local drop=/etc/ssh/sshd_config.d/00-sunsea-hardening.conf
  # 00- prefix: sshd uses the FIRST value seen, so this beats cloud-init's 50-*.conf.
  write_file 644 root:root "$drop" <<'EOF'
# Managed by the SUNSEA installer (--harden-ssh)
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
PermitRootLogin no
EOF
  if ! sshd -t; then
    rm -f "$drop"
    die "sshd config test failed; hardening reverted (SSH unchanged)"
  fi
  systemctl reload ssh 2>/dev/null || systemctl reload sshd
  log "SSH hardened: password auth + root login disabled. Test 'ssh $ADMIN_USER@$PRIMARY_IP' in a NEW terminal before closing this session."
}

install_tailscale() {
  local codename id keyfile
  codename=$(os_field VERSION_CODENAME)
  id=$(os_field ID)
  id=${id:-debian}
  if ! have tailscale; then
    [[ -n $codename ]] || die "Cannot determine distro codename for the Tailscale repo"
    install -d -m 755 /usr/share/keyrings
    retry 3 curl -fsSL "https://pkgs.tailscale.com/stable/$id/$codename.noarmor.gpg" -o /usr/share/keyrings/tailscale-archive-keyring.gpg
    retry 3 curl -fsSL "https://pkgs.tailscale.com/stable/$id/$codename.tailscale-keyring.list" -o /etc/apt/sources.list.d/tailscale.list
    APT_UPDATED=0
    apt_install tailscale
  fi
  systemctl enable --now tailscaled >/dev/null 2>&1
  if tailscale ip -4 >/dev/null 2>&1; then
    tailscale set --ssh >/dev/null 2>&1 || true
    log "Tailscale already connected ($(tailscale ip -4 | head -1)); Tailscale SSH enabled"
    return 0
  fi
  keyfile=$(mktemp)
  chmod 600 "$keyfile"
  printf '%s' "$TS_AUTHKEY" >"$keyfile"
  if timeout 120 tailscale up --authkey="file:$keyfile" --ssh --hostname "sunsea-$(hostname -s)" >/dev/null 2>&1 \
    || timeout 120 tailscale up --authkey="$TS_AUTHKEY" --ssh --hostname "sunsea-$(hostname -s)" >/dev/null 2>&1; then
    log "Tailscale connected as sunsea-$(hostname -s) ($(tailscale ip -4 2>/dev/null | head -1))"
  else
    warn "tailscale up failed (expired/used auth key?). Re-run with a fresh --tailscale-authkey."
  fi
  rm -f "$keyfile"
  if [[ $SKIP_FIREWALL -ne 1 ]] && have ufw; then ufw allow in on tailscale0 >/dev/null 2>&1 || true; fi
}

step_remote_access() {
  if [[ ${#SSH_KEYS[@]} -gt 0 || -n $TS_AUTHKEY ]]; then
    install_admin_keys
  else
    log "No SSH keys / Tailscale requested: remote support access not configured"
    log "  (add later: re-run the installer with --ssh-key or --tailscale-authkey)"
  fi
  if [[ -n $TS_AUTHKEY ]]; then install_tailscale; fi
  if [[ $HARDEN_SSH -eq 1 ]]; then harden_ssh; fi
}

# ---- finish ------------------------------------------------------------------
write_credentials_file() {
  [[ $FIRST_INSTALL -eq 1 || ! -f $ROOT_CRED_FILE ]] || return 0
  (
    umask 077
    cat >"$ROOT_CRED_FILE" <<EOF
SUNSEA ERP credentials - generated $(date -Is) - keep private
URL                  : $PUBLIC_URL
ERP admin username   : $(env_get ADMIN_USERNAME "$ENV_FILE")
ERP admin email      : $(env_get ADMIN_EMAIL "$ENV_FILE")
ERP admin password   : $(env_get ADMIN_PASSWORD "$ENV_FILE")   (initial password; change it in the app, or run: sunsea reset-admin-password)
Database             : postgresql://127.0.0.1:5432/$DB_NAME  user=$DB_USER
Database password    : $(env_get DATABASE_URL "$ENV_FILE" | sed -E 's#^[a-z]+://[^:]+:([^@]*)@.*#\1#')
Backend config       : $ENV_FILE
SSH admin user       : $ADMIN_USER
EOF
  )
  chmod 600 "$ROOT_CRED_FILE"
}

print_box() { # lines as args, to the real terminal (fd 3)
  local line max=0 bar
  for line in "$@"; do
    if [[ ${#line} -gt $max ]]; then max=${#line}; fi
  done
  bar=$(printf '%*s' $((max + 4)) '' | tr ' ' '=')
  {
    printf '\n%s\n' "$bar"
    for line in "$@"; do printf '| %-*s |\n' "$max" "$line"; done
    printf '%s\n\n' "$bar"
  } >&3
}

append_created_users() { # extra accounts to the root-only credentials file
  local c lbl cu cp
  if [[ ${#CREATED_USERS[@]} -eq 0 ]]; then return 0; fi
  {
    printf '\n# Accounts created by the installer on %s\n' "$(date -Is)"
    for c in "${CREATED_USERS[@]}"; do
      IFS=$SEP read -r lbl cu cp <<<"$c"
      printf '%s: username=%s password=%s\n' "$lbl" "$cu" "$cp"
    done
  } >>"$ROOT_CRED_FILE"
  chmod 600 "$ROOT_CRED_FILE"
}

step_finalize() {
  write_credentials_file
  append_created_users
  log "Running 'sunsea doctor' ..."
  "$CLI_PATH" doctor || warn "doctor reported problems (see above); the install itself completed"
  "$CLI_PATH" backup >/dev/null 2>&1 || warn "initial backup failed (run: sunsea backup)"

  local lines=()
  lines+=("SUNSEA ERP is installed (v$INSTALLER_VERSION)")
  lines+=("")
  lines+=("URL              : $PUBLIC_URL")
  if [[ -n $ADMIN_PASSWORD_GENERATED ]]; then
    lines+=("ERP admin user   : $(env_get ADMIN_USERNAME "$ENV_FILE")")
    lines+=("ERP admin email  : $(env_get ADMIN_EMAIL "$ENV_FILE")")
    lines+=("ERP admin pass   : $ADMIN_PASSWORD_GENERATED")
  else
    lines+=("ERP admin       : unchanged (re-run; see $ROOT_CRED_FILE)")
  fi
  local c lbl cu cp
  for c in "${CREATED_USERS[@]}"; do
    IFS=$SEP read -r lbl cu cp <<<"$c"
    lines+=("$lbl: $cu / $cp")
  done
  lines+=("Image storage   : $(env_get STORAGE_DRIVER "$ENV_FILE") ($UPLOADS_DIR)")
  lines+=("DB credentials  : $ENV_FILE (DATABASE_URL)")
  lines+=("Credentials file: $ROOT_CRED_FILE (mode 600)")
  lines+=("Install log     : $LOG_FILE")
  if [[ -n $TLS_NOTE ]]; then
    lines+=("" "NOTE: $TLS_NOTE")
  fi
  if [[ $BACKEND_OK -ne 1 ]]; then
    lines+=("" "WARNING: backend not healthy yet -> sunsea logs backend -n 100")
  fi
  lines+=("" "Top commands:")
  lines+=("  sunsea status            overview of services, URL, version")
  lines+=("  sunsea doctor            health checklist with fix hints")
  lines+=("  sunsea logs backend -f   follow the backend log")
  lines+=("  sunsea update            backup, pull, rebuild, auto-rollback")
  lines+=("  sunsea support-bundle    collect diagnostics to send to support")
  print_box "${lines[@]}"
  log "Installation finished"
}

# =============================================================================
# main
# =============================================================================
main() {
  load_saved_conf
  parse_args "$@"
  [[ $EUID -eq 0 ]] || { echo "Must run as root (use: sudo bash install.sh ...)" >&2; exit 1; }
  detect_local_checkout
  setup_logging
  validate_args
  export DEBIAN_FRONTEND=noninteractive
  if [[ $ASSUME_YES -ne 1 ]] && tty_available; then INTERACTIVE=1; fi
  preflight
  exec 0</dev/null # children must never read the (possibly piped) script from stdin

  run_wizard
  collect_ssh_keys
  check_harden
  compute_tls_and_url
  wiz_final_confirm
  print_plan

  step "Base system (packages, time sync, swap, journald)"; step_base_system
  step "Installing Node.js 22 (NodeSource)";                 step_nodejs
  step "Installing PostgreSQL";                              step_postgres
  step "Installing Chromium + fonts (PDF generation)";       step_chromium
  step "Creating system user and directories";               step_user_dirs
  step "Fetching application source";                        step_fetch_source
  step "Configuring nginx and TLS";                          step_nginx_tls
  step "Writing backend configuration";                      step_backend_env
  step "Building backend";                                   step_build_backend
  step "Building frontend";                                  step_build_frontend
  step "Applying database schema";                           step_db_schema
  step "Installing services, timers and MOTD";               step_services
  step "Security (fail2ban, firewall, auto-updates)";        step_security
  step "Remote support access (SSH keys, Tailscale)";        step_remote_access
  step "Verifying installation";                             step_finalize
}

load_saved_conf() {
  if [[ -f $CONF_FILE ]]; then
    # shellcheck source=/dev/null
    . "$CONF_FILE"
  fi
}

main "$@"; exit $?
