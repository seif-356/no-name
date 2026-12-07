#!/bin/bash
# DormVPN for macOS: first-run setup (the Mac version of the Windows admin wizard).
#   1. installs the AWS CLI for your user only (official Amazon installer, no password needed)
#   2. downloads the sing-box engine into data/engine (used to make the server's keys)
#   3. signs you in to AWS (aws login in the browser, or an access key)
#   4. picks the region and the spending limit
#   5. creates the VPN server (runs deploy.sh)
# Safe to re-run: each step is skipped when it's already done.
# ./setup.sh --install-only stops after steps 1-2.
set -euo pipefail
. "$(dirname "$0")/lib/common.sh"

SINGBOX_VERSION=1.14.4
PROFILE=dormvpn
REGIONS="eu-central-1 eu-west-1 eu-west-2 eu-west-3 eu-north-1 eu-south-2 us-east-1 us-east-2 us-west-2 ca-central-1 ap-south-1 ap-southeast-1 ap-southeast-2 ap-northeast-1 ap-northeast-2"

[ "$(uname -s)" = Darwin ] || die "this setup is for macOS"

# ------------------------------------------------------------------ 1. AWS CLI
# Installed for this user only, into ~/aws-cli (no sudo / password needed), linked as ~/.local/bin/aws.
step "AWS CLI"
if command -v aws >/dev/null 2>&1 || [ -x "$HOME/aws-cli/aws-cli/aws" ] || [ -x /usr/local/bin/aws ]; then
  find_aws; say "already installed: $(aws --version)"
else
  tmp="$(mktemp -d)"
  say "downloading the AWS CLI installer from awscli.amazonaws.com"
  curl -fL --retry 3 -o "$tmp/AWSCLIV2.pkg" https://awscli.amazonaws.com/AWSCLIV2.pkg
  sig="$(pkgutil --check-signature "$tmp/AWSCLIV2.pkg")"
  # Amazon's Developer ID team (AMZN Mobile LLC) + Apple notarization
  { printf '%s' "$sig" | grep -q '(94KV3E626L)' && printf '%s' "$sig" | grep -q 'trusted by the Apple notary service'; } \
    || die "the AWS CLI installer isn't signed by Amazon's developer ID; not installing it"
  cat > "$tmp/choices.xml" <<XML
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><array><dict>
  <key>choiceAttribute</key><string>customLocation</string>
  <key>attributeSetting</key><string>$HOME/aws-cli</string>
  <key>choiceIdentifier</key><string>default</string>
</dict></array></plist>
XML
  mkdir -p "$HOME/aws-cli"
  installer -pkg "$tmp/AWSCLIV2.pkg" -target CurrentUserHomeDirectory -applyChoiceChangesXML "$tmp/choices.xml"
  rm -rf "$tmp"
  mkdir -p "$HOME/.local/bin"
  ln -sf "$HOME/aws-cli/aws-cli/aws" "$HOME/.local/bin/aws"
  ln -sf "$HOME/aws-cli/aws-cli/aws_completer" "$HOME/.local/bin/aws_completer"
  if ! grep -q '.local/bin' "$HOME/.zprofile" 2>/dev/null; then
    echo 'export PATH="$HOME/.local/bin:$PATH"' >> "$HOME/.zprofile"
    say "added ~/.local/bin to your PATH in ~/.zprofile (open a new Terminal window to use 'aws')"
  fi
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

[ "${1:-}" = "--install-only" ] && { say ""; say "tools installed. Next: ./setup.sh (signs you in to AWS and creates the VPN)"; exit 0; }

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
  # only regions that are BOTH enabled on this account (ec2 describe-regions lists enabled ones only)
  # AND offer Lightsail; then time those from here
  say "checking which regions your AWS account can use..."
  ls_regions="$(aws lightsail get-regions --profile "$PROFILE" --region us-east-1 --query 'regions[].name' --output text 2>/dev/null)"
  on_regions="$(aws ec2 describe-regions --profile "$PROFILE" --region us-east-1 --query 'Regions[].RegionName' --output text 2>/dev/null)"
  usable=''
  for r in ${ls_regions:-$REGIONS}; do
    if [ -z "$on_regions" ] || printf '%s\n' $on_regions | grep -qx "$r"; then usable="$usable $r"; fi
  done
  [ -z "$on_regions" ] && say "(couldn't list your account's enabled regions; each choice is still checked below)"
  [ -n "$usable" ] || die "no Lightsail region is enabled on this account"
  say "measuring which of them answers fastest from here..."
  best=''; best_ms=99999
  for r in $usable; do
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
