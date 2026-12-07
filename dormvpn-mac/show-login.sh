#!/bin/bash
# Prints the admin panel link and login.
set -euo pipefail
. "$(dirname "$0")/lib/common.sh"
load_config
printf 'Admin panel: %s\nUsername:    %s\nPassword:    %s\nServer IP:   %s\n' "${api_url:-not deployed}" "${admin_user:-admin}" "$(admin_password || echo '?')" "${ip:-none}"
