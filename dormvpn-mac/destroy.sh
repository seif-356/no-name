#!/bin/bash
# Deletes DormVPN from AWS: VPN server and address, API/admin panel, user database, logs, budget, IAM role.
# Then checks nothing is left billing. Your AWS account and sign-in are not touched. Safe to re-run.
# Usage: ./destroy.sh        (asks you to type DELETE)
#        ./destroy.sh --yes
set -uo pipefail
. "$(dirname "$0")/lib/common.sh"
find_aws
load_config

# deleting the server you're connected through would cut this Mac's internet halfway
mine="$(curl -s -m 15 https://checkip.amazonaws.com | tr -d '[:space:]')"
if [ -n "${ip:-}" ] && [ "$mine" = "$ip" ]; then
  say "STOPPED: this Mac is connected through DormVPN ($mine). Nothing was deleted. Disconnect the VPN first."
  exit 1
fi
if [ "${1:-}" != "--yes" ]; then
  read -r -p "Delete DormVPN (${ip:-no server}) and all its users from AWS? Type DELETE to confirm: " a
  [ "$a" = DELETE ] || { say Cancelled.; exit 0; }
fi

retry() { for i in 1 2 3 4 5; do "$@" >/dev/null 2>&1 && return 0; sleep 6; done; return 1; }
servers() { aws lightsail get-instances "${SP[@]}" --query "instances[?tags[?key=='Name' && value=='dormvpn-server']].name" --output text; }

for n in $(servers); do retry aws lightsail delete-instance "${SP[@]}" --instance-name "$n" && say "server $n deleted"; done
aws lightsail get-static-ip "${SP[@]}" --static-ip-name dormvpn-ip >/dev/null 2>&1 && \
  retry aws lightsail release-static-ip "${SP[@]}" --static-ip-name dormvpn-ip && say "address released"
aws lambda get-function "${P[@]}" --function-name dormvpn-api >/dev/null 2>&1 && \
  retry aws lambda delete-function "${P[@]}" --function-name dormvpn-api && say "admin panel deleted"
aws dynamodb describe-table "${P[@]}" --table-name dormvpn >/dev/null 2>&1 && \
  retry aws dynamodb delete-table "${P[@]}" --table-name dormvpn && say "user database deleted"
aws logs delete-log-group "${P[@]}" --log-group-name /aws/lambda/dormvpn-api >/dev/null 2>&1

acct="$(aws sts get-caller-identity "${IP[@]}" --query Account --output text)"
aws budgets delete-budget --profile "$aws_profile" --region us-east-1 --account-id "$acct" --budget-name DormVPN-Spend-Limit >/dev/null 2>&1

aws iam detach-role-policy "${IP[@]}" --role-name dormvpn-api --policy-arn arn:aws:iam::aws:policy/service-role/AWSLambdaBasicExecutionRole >/dev/null 2>&1
aws iam delete-role-policy "${IP[@]}" --role-name dormvpn-api --policy-name dormvpn-api-policy >/dev/null 2>&1
aws iam delete-role "${IP[@]}" --role-name dormvpn-api >/dev/null 2>&1

say ""; say "checking that nothing is left..."
left=""
v="$(servers)" || left="$left server(could not check)"
[ -n "$v" ] && left="$left server:$v"
aws lightsail get-static-ip "${SP[@]}" --static-ip-name dormvpn-ip >/dev/null 2>&1 && left="$left address"
aws lambda get-function "${P[@]}" --function-name dormvpn-api >/dev/null 2>&1 && left="$left admin-panel"
st="$(aws dynamodb describe-table "${P[@]}" --table-name dormvpn --query Table.TableStatus --output text 2>/dev/null)"
[ -n "$st" ] && [ "$st" != DELETING ] && left="$left user-database"
if [ -n "$left" ]; then
  say "NOT finished, still there:$left"
  say "Run this again in a minute. Local settings were kept so it can finish the job."
  exit 1
fi

security delete-generic-password -s dormvpn-admin >/dev/null 2>&1
rm -f "$STATE" "$CONFIG" "$DATA/userdata.sh"
say "everything is gone from AWS"
