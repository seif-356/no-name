# DormVPN for macOS (admin side)

Mac port of the admin tooling from [NotCodingRN/dormvpn](https://github.com/NotCodingRN/dormvpn) (copied at commit `f97f40e`).
The Windows GUI apps (C#/WinForms) are replaced by bash scripts. The AWS side is identical:
`server/` (Lambda API, admin panel, meter, server bootstrap) is copied unchanged.

## Run it

```bash
cd dormvpn-mac
./setup.sh
```

`setup.sh` does, in order (each step is skipped if already done):

1. Installs the AWS CLI from Amazon's official `.pkg` (checks Amazon's signature, asks for your Mac password).
2. Downloads sing-box 1.14.4 for your Mac's CPU into `data/engine` (needed to generate the server's REALITY keys).
3. Signs you in to AWS as profile `dormvpn`: `aws login` (browser, no stored keys) or an IAM access key.
4. Measures the fastest Lightsail region, asks for the monthly spending limit and alert email.
5. Runs `deploy.sh`: creates the $5 Lightsail server (TCP 443 only), static IP, Lambda API + admin panel, DynamoDB table, budget.

At the end it prints the admin panel URL, username and password.

## Other commands

| Command | What it does |
|---|---|
| `./deploy.sh` | Update the server/panel (safe to re-run). `--replace-server` forces a new instance. |
| `./show-login.sh` | Print the panel link and login. |
| `./admin-password.sh` | Generate a new admin password. |
| `./destroy.sh` | Delete everything from AWS and verify nothing is left billing. |

## Differences from the Windows version

- Settings live in `data/config.env` and `data/state.env` (mode 600, git-ignored), not JSON.
- The admin password is in the macOS Keychain (`dormvpn-admin`), not DPAPI.
- No "Build installer" for the Windows user app. Users connect with Hiddify (Mac, iPhone, Android, Windows)
  using the **Phone** QR/link in the admin panel. That route has no in-app usage display, but limits still apply.
- Does not migrate old EC2 installs (only relevant to installs made by early Windows versions).

**Back up `data/`.** It holds the keys and the record of what to delete. Lose it and you must remove the AWS resources by hand.
