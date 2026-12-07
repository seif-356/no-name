#!/bin/bash
# Creates or updates the whole DormVPN setup in AWS from a Mac (port of deploy.ps1). Safe to re-run.
#   - VPN server: $5 Lightsail instance (1 TB/month), static IP, IPv6 out, only TCP 443 open
#   - API + admin panel: DynamoDB table + Lambda with a public HTTPS URL, in aws_region
#   - the API's IAM role, the admin login (first run), and keys (first run)
# The server is only replaced when its bootstrap changed (or with --replace-server); the IP stays.
set -uo pipefail
. "$(dirname "$0")/lib/common.sh"
REPLACE=0; [ "${1:-}" = "--replace-server" ] && REPLACE=1
find_aws
load_config
# keep the Mac awake while this runs (a sleeping Mac pauses the deploy halfway); ends with this script
caffeinate -i -s -w $$ >/dev/null 2>&1 &

acct="$(aws sts get-caller-identity "${IP[@]}" --query Account --output text 2>/dev/null)" \
  || die "AWS sign-in for profile '$aws_profile' doesn't work. Run: aws login --profile $aws_profile"
sr="$server_region"
aws lightsail get-regions "${SP[@]}" >/dev/null 2>&1 || die "Lightsail isn't available in $sr for this account"
say "AWS account $acct, panel in $aws_region, VPN server in $sr"

# ------------------------------------------------------------------ 1. keys
step "keys"
if [ -z "${reality_private_key:-}" ] || [ -z "${reality_public_key:-}" ] || [ -z "${short_id:-}" ]; then
  sb="$(engine)"
  kp="$("$sb" generate reality-keypair)"
  set_config reality_private_key "$(printf '%s\n' "$kp" | awk '/PrivateKey:/{print $2}')"
  set_config reality_public_key  "$(printf '%s\n' "$kp" | awk '/PublicKey:/{print $2}')"
  set_config short_id "$("$sb" generate rand 8 --hex | tr -d '[:space:]')"
  [ -z "${sni:-}" ] && set_config sni www.microsoft.com
  [ -n "$reality_private_key" ] && [ -n "$reality_public_key" ] || die "could not generate REALITY keys"
  say "generated new REALITY keys"
fi
sni="${sni:-www.microsoft.com}"
[ -z "${token_key:-}" ] && set_config token_key "$(new_token 32)"
[ -z "${server_token:-}" ] && set_config server_token "$(new_token 32)"
say ok

# ------------------------------------------------------------------ 2. address
step "address"
if ! aws lightsail get-static-ip "${SP[@]}" --static-ip-name dormvpn-ip >/dev/null 2>&1; then
  aws lightsail allocate-static-ip "${SP[@]}" --static-ip-name dormvpn-ip >/dev/null || die "could not get a static IP"
fi
new_ip="$(aws lightsail get-static-ip "${SP[@]}" --static-ip-name dormvpn-ip --query staticIp.ipAddress --output text)"
say "address $new_ip"

# ------------------------------------------------------------------ 3. IAM role for the API
step "permissions"
api_role="$(init_role dormvpn-api lambda.amazonaws.com arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole \
"{\"Version\":\"2012-10-17\",\"Statement\":[
 {\"Effect\":\"Allow\",\"Action\":[\"dynamodb:GetItem\",\"dynamodb:PutItem\",\"dynamodb:UpdateItem\",\"dynamodb:DeleteItem\",\"dynamodb:Scan\"],\"Resource\":\"arn:aws:dynamodb:$aws_region:$acct:table/dormvpn\"},
 {\"Effect\":\"Allow\",\"Action\":\"lightsail:GetInstanceState\",\"Resource\":\"*\"},
 {\"Effect\":\"Allow\",\"Action\":[\"lightsail:StartInstance\",\"lightsail:StopInstance\"],\"Resource\":\"arn:aws:lightsail:$sr:$acct:Instance/*\",\"Condition\":{\"StringEquals\":{\"aws:ResourceTag/Name\":\"dormvpn-server\"}}}]}")" \
  || die "could not set up the API's IAM role"
say ok

# ------------------------------------------------------------------ 4. database
step "database"
if ! aws dynamodb describe-table "${P[@]}" --table-name dormvpn >/dev/null 2>&1; then
  aws dynamodb create-table "${P[@]}" --table-name dormvpn --attribute-definitions AttributeName=pk,AttributeType=S \
    --key-schema AttributeName=pk,KeyType=HASH --billing-mode PAY_PER_REQUEST --tags Key=Name,Value=dormvpn >/dev/null \
    || die "could not create the database"
  aws dynamodb wait table-exists "${P[@]}" --table-name dormvpn
  say "created table dormvpn"
fi
ttl="$(aws dynamodb describe-time-to-live "${P[@]}" --table-name dormvpn --query TimeToLiveDescription.TimeToLiveStatus --output text 2>/dev/null)"
if [ "$ttl" != ENABLED ] && [ "$ttl" != ENABLING ]; then
  aws dynamodb update-time-to-live "${P[@]}" --table-name dormvpn --time-to-live-specification "Enabled=true,AttributeName=expires" >/dev/null
fi
say ok

# ------------------------------------------------------------------ 5. API + admin panel
step "API and admin panel"
work="$(mktemp -d)"
cp "$SERVER_DIR/api.py" "$SERVER_DIR/panel.html" "$work/"
(cd "$work" && zip -q api.zip api.py panel.html)
envf="$work/env.json"
printf '{"Variables":{"TABLE":"dormvpn","TOKEN_KEY":"%s","SERVER_TOKEN":"%s"}}' "$token_key" "$server_token" > "$envf"
if ! aws lambda get-function "${P[@]}" --function-name dormvpn-api >/dev/null 2>&1; then
  ok=0
  for i in 1 2 3 4 5 6; do   # a brand-new role can take a few seconds before Lambda accepts it
    if aws lambda create-function "${P[@]}" --function-name dormvpn-api --runtime python3.13 --handler api.handler \
         --role "$api_role" --zip-file "fileb://$work/api.zip" --timeout 15 --memory-size 512 \
         --environment "file://$envf" --description "DormVPN API and admin panel" --tags Name=dormvpn >/dev/null 2>&1; then
      ok=1; break
    fi
    sleep 8
  done
  [ "$ok" = 1 ] || { rm -rf "$work"; die "could not create the Lambda function"; }
  aws lambda wait function-active-v2 "${P[@]}" --function-name dormvpn-api
  say "created function dormvpn-api"
else
  aws lambda update-function-code "${P[@]}" --function-name dormvpn-api --zip-file "fileb://$work/api.zip" >/dev/null
  aws lambda wait function-updated-v2 "${P[@]}" --function-name dormvpn-api
  aws lambda update-function-configuration "${P[@]}" --function-name dormvpn-api --environment "file://$envf" --memory-size 512 >/dev/null
  aws lambda wait function-updated-v2 "${P[@]}" --function-name dormvpn-api
  say "updated function dormvpn-api"
fi
rm -rf "$work"

url="$(aws lambda get-function-url-config "${P[@]}" --function-name dormvpn-api --query FunctionUrl --output text 2>/dev/null)"
if [ -z "$url" ] || [ "$url" = None ]; then
  url="$(aws lambda create-function-url-config "${P[@]}" --function-name dormvpn-api --auth-type NONE --query FunctionUrl --output text)" \
    || die "could not create the panel URL"
  aws lambda add-permission "${P[@]}" --function-name dormvpn-api --statement-id public-url --action lambda:InvokeFunctionUrl \
    --principal '*' --function-url-auth-type NONE >/dev/null
  aws lambda add-permission "${P[@]}" --function-name dormvpn-api --statement-id public-url-invoke --action lambda:InvokeFunction \
    --principal '*' --invoked-via-function-url >/dev/null
fi
url="${url%/}"
set_state api_url "$url"
say "panel: $url"

# ------------------------------------------------------------------ 6. admin login (first run only)
if [ -z "${admin_user:-}" ]; then
  pw="$(new_password)"
  invoke_api_direct "{\"admin_action\":\"set_admin\",\"username\":\"admin\",\"password\":\"$pw\"}"
  save_admin_login admin "$pw" "$url"
  say "created admin login (saved in your Keychain as 'dormvpn-admin')"
fi

# ------------------------------------------------------------------ 7. VPN server
step "VPN server"
base="{\"log\":{\"level\":\"warn\",\"timestamp\":true},\"inbounds\":[{\"type\":\"vless\",\"tag\":\"vless-in\",\"listen\":\"::\",\"listen_port\":443,\"users\":[],\"tls\":{\"enabled\":true,\"server_name\":\"$sni\",\"reality\":{\"enabled\":true,\"handshake\":{\"server\":\"$sni\",\"server_port\":443},\"private_key\":\"$reality_private_key\",\"short_id\":[\"$short_id\"]}}}]}"
meter="{\"api_url\":\"$url\",\"server_token\":\"$server_token\"}"
meter_b64="$(tr -d '\r' < "$SERVER_DIR/dormvpn-meter.py" | gzip -9n | base64 | tr -d '\n')"
ud_file="$DATA/userdata.sh"
# fill the three placeholders of the bootstrap template (awk: no sed escaping problems)
awk -v b="$base" -v m="$meter" -v s="$meter_b64" '
  { gsub(/\r$/, "") }
  $0 == "__SERVER_BASE__" { print b; next }
  $0 == "__METER_CONF__"  { print m; next }
  { i = index($0, "__METER_SCRIPT_B64__"); if (i) { $0 = substr($0, 1, i-1) s substr($0, i+20) } print }
' "$SERVER_DIR/userdata.template.sh" > "$ud_file"
size="$(wc -c < "$ud_file" | tr -d ' ')"
[ "$size" -le 16384 ] || die "user-data is $size bytes, AWS allows 16384"
ud_hash="$(shasum -a 256 "$ud_file" | cut -c1-64)"

old="${server:-}"
current="$(server_state "$old")"
need_new=0
{ [ "$REPLACE" = 1 ] || [ "$current" = none ] || [ "$current" = terminated ] || [ "${userdata_hash:-}" != "$ud_hash" ]; } && need_new=1
up=0
if [ "$need_new" = 0 ]; then
  say "server $old is up to date ($current)"
else
  name="dormvpn-server-${ud_hash:0:8}-$((RANDOM % 9999))"
  aws lightsail create-instances "${SP[@]}" --instance-names "$name" --availability-zone "${sr}a" --blueprint-id amazon_linux_2023 \
    --bundle-id nano_3_0 --ip-address-type dualstack --user-data "file://$ud_file" --tags key=Name,value=dormvpn-server >/dev/null \
    || die "could not create the Lightsail server"
  say "new server $name, waiting for it to start"
  for i in $(seq 60); do [ "$(server_state "$name")" = running ] && break; sleep 5; done
  [ "$(server_state "$name")" = running ] || die "server $name didn't start"
  # only the VPN port: this also closes the SSH and HTTP ports Lightsail opens by default
  ok=0; for i in 1 2 3 4 5; do
    aws lightsail put-instance-public-ports "${SP[@]}" --instance-name "$name" --port-infos "fromPort=443,toPort=443,protocol=tcp,cidrs=0.0.0.0/0" >/dev/null && { ok=1; break; }
    sleep 5; done
  [ "$ok" = 1 ] || die "could not set the server's firewall"
  on="$(aws lightsail get-static-ip "${SP[@]}" --static-ip-name dormvpn-ip --query staticIp.attachedTo --output text)"
  [ -n "$on" ] && [ "$on" != None ] && aws lightsail detach-static-ip "${SP[@]}" --static-ip-name dormvpn-ip >/dev/null
  ok=0; for i in 1 2 3 4 5; do
    aws lightsail attach-static-ip "${SP[@]}" --static-ip-name dormvpn-ip --instance-name "$name" >/dev/null && { ok=1; break; }
    sleep 5; done
  [ "$ok" = 1 ] || die "could not attach the static IP"
  set_state server "$name"
  set_state ip "$new_ip"
  set_state userdata_hash "$ud_hash"
  if [ -n "$old" ] && [ "$old" != "$name" ] && [ "$(server_state "$old")" != none ]; then
    aws lightsail delete-instance "${SP[@]}" --instance-name "$old" >/dev/null && say "old server $old deleted"
  fi

  step "waiting for the server to finish setting up (2-4 minutes)"
  for i in $(seq 48); do
    sleep 10
    if nc -z -G 3 "$ip" 443 >/dev/null 2>&1; then up=1; break; fi
  done
  if [ "$up" = 1 ]; then say "server is ready"; else
    say "the server hasn't answered on port 443 after 8 minutes."
    say "It keeps setting itself up in AWS. Run ./deploy.sh again in 5 minutes: it reuses the server and finishes."
  fi
fi

# ------------------------------------------------------------------ 8. tell the API about the server
if [ "$need_new" = 0 ] || [ "$up" = 1 ]; then
  invoke_api_direct "{\"admin_action\":\"set_server\",\"instance_id\":\"$server\",\"ip\":\"$ip\",\"public_key\":\"$reality_public_key\",\"short_id\":\"$short_id\",\"sni\":\"$sni\",\"region\":\"$sr\"}"
fi

# ------------------------------------------------------------------ 9. spending limit
step "spending limit"
set_spend_limit || say "WARNING: the spending limit isn't set"

printf '\nDONE\n  Admin panel: %s\n  Username:    %s\n  Password:    %s\n' "$url" "${admin_user:-admin}" "$(admin_password || echo '(see Keychain: dormvpn-admin)')"
say "Open the panel, add users, and use the Phone button to give each user a Hiddify QR code / link."
