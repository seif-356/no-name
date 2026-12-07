# Shared helpers for setup.sh / deploy.sh / destroy.sh / admin-password.sh (macOS port of common.ps1).
# Works with the bash 3.2 that ships with macOS. No jq or python needed.
#
# Per-install data lives in ../data (or $DORMVPN_DATA):
#   config.env  AWS profile, regions, keys, tokens   (chmod 600, never commit)
#   state.env   AWS resource names, IP, panel URL
# The admin panel password goes in the macOS Keychain (service "dormvpn-admin").

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SERVER_DIR="$ROOT/server"
DATA="${DORMVPN_DATA:-$ROOT/data}"
mkdir -p "$DATA" && chmod 700 "$DATA"
CONFIG="$DATA/config.env"
STATE="$DATA/state.env"

say()  { printf '%s\n' "$*"; }
step() { printf '\n== %s\n' "$*"; }
die()  { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# ---------- config / state (KEY='value' lines, read by sourcing)
load_config() {
  [ -f "$CONFIG" ] || die "$CONFIG not found. Run ./setup.sh first."
  # shellcheck disable=SC1090
  . "$CONFIG"
  [ -f "$STATE" ] && . "$STATE"
  : "${aws_profile:?aws_profile missing in config.env}" "${aws_region:?aws_region missing in config.env}"
  server_region="${server_region:-$aws_region}"
  P=(--profile "$aws_profile" --region "$aws_region")        # panel + database region
  SP=(--profile "$aws_profile" --region "$server_region")    # VPN server region
  IP=(--profile "$aws_profile")                              # IAM / STS (global)
}

# set_kv FILE KEY VALUE: adds or replaces KEY in FILE
set_kv() {
  local file="$1" key="$2" val="$3" tmp
  touch "$file"; chmod 600 "$file"
  tmp="$(mktemp)"
  grep -v "^${key}=" "$file" > "$tmp" || true
  printf '%s=%q\n' "$key" "$val" >> "$tmp"
  mv "$tmp" "$file"; chmod 600 "$file"
  eval "$key=\$val"
}
set_config() { set_kv "$CONFIG" "$1" "$2"; }
set_state()  { set_kv "$STATE" "$1" "$2"; }

# ---------- tools
find_aws() {
  command -v aws >/dev/null 2>&1 && return 0
  local d
  for d in "$HOME/.local/bin" "$HOME/aws-cli/aws-cli" /usr/local/bin; do
    [ -x "$d/aws" ] && { PATH="$d:$PATH"; export PATH; return 0; }
  done
  die "AWS CLI not found. Run ./setup.sh (it installs it)."
}

# sing-box binary, which setup.sh downloads into data/engine
engine() {
  local e="$DATA/engine/sing-box"
  [ -x "$e" ] && { echo "$e"; return; }
  command -v sing-box >/dev/null 2>&1 && { command -v sing-box; return; }
  die "sing-box not found in $DATA/engine. Run ./setup.sh."
}

# Random URL-safe token (default 32 bytes)
new_token() { openssl rand -base64 "${1:-32}" | tr -d '=\n' | tr '+/' '-_'; }

# Readable password like abcd-EFGH-jk23-mnpq (same alphabet as the Windows version)
new_password() {
  local alphabet='abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789' out='' i b
  for i in $(od -An -tu1 -N16 /dev/urandom); do
    out="$out${alphabet:$((i % ${#alphabet})):1}"
  done
  echo "${out:0:4}-${out:4:4}-${out:8:4}-${out:12:4}"
}

# ---------- API Lambda, invoked directly (IAM-protected admin actions). Arg: JSON payload.
invoke_api_direct() {
  local in out
  in="$(mktemp)"; out="$(mktemp)"
  printf '%s' "$1" > "$in"
  if ! aws lambda invoke "${P[@]}" --function-name dormvpn-api --cli-binary-format raw-in-base64-out \
        --payload "fileb://$in" "$out" >/dev/null; then
    rm -f "$in" "$out"; die "lambda invoke failed"
  fi
  if grep -q '"errorMessage"\|"error"' "$out"; then
    local r; r="$(cat "$out")"; rm -f "$in" "$out"; die "API: $r"
  fi
  rm -f "$in" "$out"
}

# Admin login: username + URL in config, password in the macOS Keychain
save_admin_login() {  # user password url
  set_state admin_user "$1"
  set_state api_url "$3"
  security add-generic-password -U -s dormvpn-admin -a "$1" -w "$2" >/dev/null \
    || die "could not save the admin password to the Keychain"
}
admin_password() { security find-generic-password -s dormvpn-admin -a "${admin_user:-admin}" -w 2>/dev/null; }

# ---------- VPN server on Lightsail
# running, stopped, pending, stopping, ... or none
server_state() {
  local name="${1:-${server:-}}" r
  [ -z "$name" ] && { echo none; return; }
  r="$(aws lightsail get-instance-state "${SP[@]}" --instance-name "$name" --query state.name --output text 2>/dev/null)" || { echo none; return; }
  [ -z "$r" ] && echo none || echo "$r"
}

# ---------- IAM: init_role NAME SERVICE MANAGED_ARN INLINE_POLICY_JSON -> prints role ARN
init_role() {
  local name="$1" service="$2" managed="$3" inline="$4" trust created=0
  trust="$(mktemp)"
  printf '{"Version":"2012-10-17","Statement":[{"Effect":"Allow","Principal":{"Service":"%s"},"Action":"sts:AssumeRole"}]}' "$service" > "$trust"
  if ! aws iam get-role "${IP[@]}" --role-name "$name" >/dev/null 2>&1; then
    aws iam create-role "${IP[@]}" --role-name "$name" --assume-role-policy-document "file://$trust" \
      --description DormVPN >/dev/null || { rm -f "$trust"; die "could not create IAM role $name"; }
    created=1
  fi
  rm -f "$trust"
  [ -n "$managed" ] && aws iam attach-role-policy "${IP[@]}" --role-name "$name" --policy-arn "$managed"
  if [ -n "$inline" ]; then
    local pol; pol="$(mktemp)"; printf '%s' "$inline" > "$pol"
    aws iam put-role-policy "${IP[@]}" --role-name "$name" --policy-name "$name-policy" --policy-document "file://$pol"
    rm -f "$pol"
  fi
  [ "$created" = 1 ] && { say "created IAM role $name (waiting for it to propagate)" >&2; sleep 12; }
  aws iam get-role "${IP[@]}" --role-name "$name" --query Role.Arn --output text
}

# ---------- spending limit: monthly AWS budget for DormVPN's regions, emails at 80% / 100% / forecast 100%
set_spend_limit() {
  [ -z "${budget_email:-}" ] && { say "no alert email set: skipping the spending limit"; return; }
  local usd="${budget_usd:-15}" name=DormVPN-Spend-Limit acct regions budget notes
  local C=(--profile "$aws_profile" --region us-east-1)
  acct="$(aws sts get-caller-identity "${IP[@]}" --query Account --output text)"
  if [ "$aws_region" = "$server_region" ]; then regions="\"$aws_region\""; else regions="\"$aws_region\",\"$server_region\""; fi
  budget="$(mktemp)"
  printf '{"BudgetName":"%s","BudgetType":"COST","TimeUnit":"MONTHLY","BudgetLimit":{"Amount":"%s","Unit":"USD"},"CostFilters":{"Region":[%s]},"CostTypes":{"IncludeCredit":false,"IncludeRefund":false}}' \
    "$name" "$usd" "$regions" > "$budget"
  if aws budgets describe-budget "${C[@]}" --account-id "$acct" --budget-name "$name" >/dev/null 2>&1; then
    aws budgets update-budget "${C[@]}" --account-id "$acct" --new-budget "file://$budget" >/dev/null || { rm -f "$budget"; die "could not save the budget"; }
  else
    notes="$(mktemp)"
    local sub="{\"SubscriptionType\":\"EMAIL\",\"Address\":\"$budget_email\"}"
    printf '[{"Notification":{"NotificationType":"ACTUAL","ComparisonOperator":"GREATER_THAN","Threshold":80,"ThresholdType":"PERCENTAGE"},"Subscribers":[%s]},{"Notification":{"NotificationType":"ACTUAL","ComparisonOperator":"GREATER_THAN","Threshold":100,"ThresholdType":"PERCENTAGE"},"Subscribers":[%s]},{"Notification":{"NotificationType":"FORECASTED","ComparisonOperator":"GREATER_THAN","Threshold":100,"ThresholdType":"PERCENTAGE"},"Subscribers":[%s]}]' \
      "$sub" "$sub" "$sub" > "$notes"
    aws budgets create-budget "${C[@]}" --account-id "$acct" --budget "file://$budget" \
      --notifications-with-subscribers "file://$notes" >/dev/null || { rm -f "$budget" "$notes"; die "could not save the budget"; }
    rm -f "$notes"
  fi
  rm -f "$budget"
  say "spending limit: \$$usd/month, alerts at 80% and 100%"
}
