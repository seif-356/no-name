#!/bin/bash
# Gives the admin panel a new generated password (the old one stops working, open panels sign out).
set -euo pipefail
. "$(dirname "$0")/lib/common.sh"
find_aws
load_config
user="${admin_user:-admin}"
pw="$(new_password)"
invoke_api_direct "{\"admin_action\":\"set_admin\",\"username\":\"$user\",\"password\":\"$pw\"}"
save_admin_login "$user" "$pw" "$api_url"
printf 'New admin password for %s: %s\n(saved in your Keychain as dormvpn-admin)\n' "$user" "$pw"
