# 3x-ui SOCKS5 installer

This repository installs 3x-ui on Debian or Ubuntu, creates a password-protected `mixed` inbound that accepts SOCKS5 connections, and restricts access with UFW.

## One-command install

Run as `root` on a fresh VPS. Replace the source CIDR with the public IP or CIDR that is allowed to connect to the proxy.

```bash
curl -fsSL https://raw.githubusercontent.com/lsh-okok/3x-ui-socks5-installer/main/install.sh \
  | SOCKS_PASS='replace-with-a-strong-password' \
    ALLOWED_SOURCE_CIDR='203.0.113.10/32' \
    bash
```

Optional variables are `SOCKS_USER`, `SOCKS_PORT`, and `SERVER_IP`.

```bash
curl -fsSL https://raw.githubusercontent.com/lsh-okok/3x-ui-socks5-installer/main/install.sh \
  | SOCKS_USER='proxyuser' \
    SOCKS_PASS='replace-with-a-strong-password' \
    SOCKS_PORT='10808' \
    ALLOWED_SOURCE_CIDR='203.0.113.10/32' \
    bash
```

The script prints the server address, port, username, and password after the inbound is created.

## Security notes

- Do not use `0.0.0.0/0` unless you intentionally want a public proxy.
- Also allow the selected TCP and UDP port in the VPS provider's security group.
- Change the randomly generated 3x-ui panel credentials after the first login.
- Use only on systems and networks you own or are authorized to administer.

## What it does

1. Installs prerequisites and the official 3x-ui release installer.
2. Reuses `/etc/x-ui/install-result.env` when 3x-ui is already installed.
3. Calls the current 3x-ui API with the generated Bearer token.
4. Creates a `mixed` inbound with password authentication and UDP enabled.
5. Restricts the proxy port to `ALLOWED_SOURCE_CIDR` with UFW.
