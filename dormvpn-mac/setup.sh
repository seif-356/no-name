#!/bin/bash
# DormVPN for macOS: first-run setup (the Mac version of the Windows admin wizard).
#   1. installs the AWS CLI (official Apple installer, asks for your Mac password)
#   2. downloads the sing-box engine into data/engine (used to make the server's keys)
#   3. signs you in to AWS (aws login in the browser, or an access key)
#   4. picks the region and the spending limit
#   5. creates the VPN server (runs deploy.sh)
# Safe to re-run: each step is skipped when it's already done.
set -euo pipefail
. "$(dirname "$0")/lib/common.sh"

SINGBOX_VERSION=1.14.4
PROFILE=dormvpn
REGIONS="eu-central-1 eu-west-1 eu-west-2 eu-west-3 eu-north-1 eu-south-2 us-east-1 us-east-2 us-west-2 ca-central-1 ap-south-1 ap-southeast-1 ap-southeast-2 ap-northeast-1 ap-northeast-2"

[ "$(uname -s)" = Darwin ] || die "this setup is for macOS"

# ------------------------------------------------------------------ 1. AWS CLI
step "AWS CLI"
if command -v aws >/dev/null 2>&1 || [ -x /usr/local/bin/aws ]; then
  find_aws; say "already installed: $(aws --version)"
else
  pkg="$(mktemp -d)/AWSCLIV2.pkg"
  say "downloading the AWS CLI installer from awscli.amazonaws.com"
  curl -fL --retry 3 -o "$pkg" https://awscli.amazonaws.com/AWSCLIV2.pkg
  pkgutil --check-signature "$pkg" | grep -q "Amazon" || die "the AWS CLI installer isn't signed by Amazon; not installing it"
  say "installing (macOS asks for your password)"
  sudo installer -pkg "$pkg" -target /
  rm -f "$pkg"
  find_aws; say "installed: $(aws --version)"
fi

# ------------------------------------------------------------------ 2. sing-box engine
step "VPN engine (sing-box $SINGBOX_VERSION)"
if [ -x "$DATA/engine/sing-box" ]; then
  say "already there"
else
  case "$(uname -m)" in arm64) arch=arm64 ;; x86_64) arch=amd64 ;; *) die "unsupported Mac CPU $(uname -m)" ;; esac
  name="sing-box-$SINGBOX_VERSION-darwin-$arch"
  tmp="$(mktemp -d)"
  curl -fL --retry 3 -o "$tmp/sb.tgz" "https://github.com/SagerNet/sing-box/releases/download/v$SINGBOX_VERSION/$name.tar.gz"
  tar -xzf "$tmp/sb.tgz" -C "$tmp"
  mkdir -p "$DATA/engine"
  cp "$tmp/$name/sing-box" "$tmp/$name/LICENSE" "$DATA/engine/"
  chmod 755 "$DATA/engine/sing-box"
  xattr -d com.apple.quarantine "$DATA/engine/sing-box" 2>/dev/null || true
  rm -rf "$tmp"
fi
"$DATA/engine/sing-box" version | head -1

# ------------------------------------------------------------------ 3. AWS sign-in
step "AWS account"
if aws sts get-caller-identity --profile "$PROFILE" >/dev/null 2>&1; then
  say "signed in as $(aws sts get-caller-identity --profile "$PROFILE" --query Arn --output text)"
else
  say "How do you want to sign in?"
  say "  1) aws login: opens the AWS console in your browser, no keys stored (needs AWS CLI 2.32+)"
  say "  2) access key: paste an IAM access key ID and secret (stored in ~/.aws/credentials)"
  read -r -p "Choose 1 or 2 [1]: " how
  if [ "${how:-1}" = 2 ]; then
    read -r -p "Access key ID: " kid
    read -r -s -p "Secret access key (hidden): " ksec; echo
    aws configure set aws_access_key_id "$kid" --profile "$PROFILE"
    aws configure set aws_secret_access_key "$ksec" --profile "$PROFILE"
    unset ksec
  else
    aws configure set region eu-central-1 --profile "$PROFILE"
    aws login --profile "$PROFILE" || die "aws login failed. Update the AWS CLI, or re-run and choose 2 (access key)."
  fi
  aws sts get-caller-identity --profile "$PROFILE" >/dev/null || die "AWS didn't accept the sign-in"
  say "signed in as $(aws sts get-caller-identity --profile "$PROFILE" --query Arn --output text)"
fi
touch "$CONFIG"; chmod 600 "$CONFIG"
set_config aws_profile "$PROFILE"

# ------------------------------------------------------------------ 4. region + spending limit
step "Region"
. "$CONFIG"
if [ -n "${aws_region:-}" ] && [ -f "$STATE" ] && grep -q '^api_url=' "$STATE"; then
  say "panel already lives in $aws_region (it never moves once created)"
else
  say "measuring which Lightsail region answers fastest from here..."
  best=''; best_ms=99999
  for r in $REGIONS; do
    t="$(curl -s -o /dev/null -m 3 -w '%{time_connect}' "https://lightsail.$r.amazonaws.com" || echo 9)"
    ms="$(awk -v t="$t" 'BEGIN{printf "%d", t*1000}')"
    [ "$ms" -gt 0 ] && printf '  %-16s %5s ms\n' "$r" "$ms"
    if [ "$ms" -gt 0 ] && [ "$ms" -lt "$best_ms" ]; then best="$r"; best_ms="$ms"; fi
  done
  read -r -p "Region [${best:-eu-central-1}]: " reg
  reg="${reg:-${best:-eu-central-1}}"
  aws lightsail get-bundles --profile "$PROFILE" --region "$reg" --query 'bundles[0].bundleId' --output text >/dev/null 2>&1 \
    || die "your account can't use Lightsail in $reg (it may need turning on under Account > AWS Regions). Re-run and pick another."
  set_config aws_region "$reg"
fi

step "Spending limit"
read -r -p "Monthly spending limit in USD [${budget_usd:-15}]: " usd
set_config budget_usd "${usd:-${budget_usd:-15}}"
read -r -p "Email for budget alerts [${budget_email:-none}]: " mail
[ -n "$mail" ] && set_config budget_email "$mail"

# ------------------------------------------------------------------ 5. create
step "Creating the VPN (5-10 minutes)"
"$ROOT/deploy.sh"
