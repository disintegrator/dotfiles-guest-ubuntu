#!/usr/bin/env bash

set -euf -o pipefail


log() {
  local level=$1 message=$2
  shift 2
  gum log --structured --level "$level" "$message" "$@"
}

info() {
  log info "$@"
}
warn() {
  log warn "$@"
}
err() {
  log error "$@"
}

pink=212
reboot_needed=0
heading() { gum style --foreground "$pink" --bold "$1"; }
kv()      { printf '  %s  %s\n' "$(gum style --foreground 240 --width 10 "$1")" "$(gum style --bold "$2")"; }

# write_root_file PATH CONTENT: write as root only when the content differs.
# Returns 0 when the file changed, 1 when it was already up to date.
write_root_file() {
  local path=$1 content=$2
  if [[ -f $path ]] && [[ "$(<"$path")" == "$content" ]]; then
    return 1
  fi
  sudo install -d -m 0755 "$(dirname "$path")"
  printf '%s\n' "$content" | sudo tee "$path" >/dev/null
  sudo chmod 0644 "$path"
  info "Wrote" path "$path"
  return 0
}

docker_post() {
  if ! getent group docker >/dev/null; then
    sudo groupadd docker
    info "Created docker group"
  fi

  if ! id -nG "$USER" | tr ' ' '\n' | grep -qx docker; then
    sudo usermod -aG docker "$USER"
    info "Added $USER to docker group"
  fi
}
docker_post

# Ubuntu mounts /tmp as tmpfs, so temporary files eat RAM. Mask the mount unit
# so /tmp is a plain directory on disk from the next boot. Never unmount it
# live: programs with files in /tmp would lose them.
tmp_on_disk() {
  local state
  state=$(systemctl is-enabled tmp.mount 2>/dev/null || true)
  if [[ $state != masked ]]; then
    sudo systemctl mask tmp.mount >/dev/null 2>&1
    info "Masked tmp.mount; /tmp moves to disk on the next reboot"
  fi
  if findmnt -n -t tmpfs /tmp >/dev/null 2>&1; then
    reboot_needed=1
  fi
}
tmp_on_disk

# Trim free blocks daily at a fixed time instead of Ubuntu's default weekly
# randomized run. Mirrors the drop-in on the existing devbox.
fstrim_schedule() {
  if write_root_file /etc/systemd/system/fstrim.timer.d/override.conf "$(cat <<EOF2
[Timer]
OnCalendar=
OnCalendar=*-*-* 04:00:00 UTC
RandomizedDelaySec=0
AccuracySec=1min
EOF2
)"; then
    sudo systemctl daemon-reload
  fi
  if ! systemctl is-enabled --quiet fstrim.timer 2>/dev/null || ! systemctl is-active --quiet fstrim.timer; then
    sudo systemctl enable --now fstrim.timer >/dev/null 2>&1
    info "Enabled fstrim.timer"
  fi
}
fstrim_schedule

# Optionally route the machine through the iron-proxy gateway. This relies on
# the host running iron-proxy with a tunnel listener, and ets-iron to swap the
# GitHub and Google Cloud placeholders for live tokens (see dotfiles-host), so
# it is opt-in. Once opted in, re-runs reconcile the files and only prompt for
# answers they have not recorded yet.
#
# Once it is on, failures on GitHub and *.googleapis.com hosts nearly always
# need fixing on the host, not here:
#   - "CONNECT tunnel failed, response 403" (other hosts still work): ets-iron
#     is not running on the host. iron-proxy fails closed, so until it is up,
#     gh, gcloud and installing tools from GitHub (most of [tools]) fail too.
#   - HTTP 503: the provider is not logged in on the host (gh or gcloud). Just
#     after a login it can take about 15 seconds to recover by itself.
#   - HTTP 403 from the proxy: the request carried a credential other than the
#     placeholder, or went over plain http://. Tokens are only injected on TLS.
proxy_setup() {
  # 100.64.0.0/10 is the CGNAT range Tailscale assigns from; .ts.net is MagicDNS.
  local no_proxy="localhost,127.0.0.1,::1,.ts.net,100.64.0.0/10"
  local ca_dst="/usr/local/share/ca-certificates/iron-ca.crt"
  local ca_src="$HOME/iron-ca.crt"
  local apt_conf="/etc/apt/apt.conf.d/99-proxy"
  # Google Cloud stubs. Neither holds a secret: Google client libraries
  # (Application Default Credentials) and gsutil "refresh" these stub refresh
  # tokens at https://oauth2.googleapis.com/token, which the host answers itself
  # with the __secret_gcloud_token placeholder. ets-iron then swaps that
  # placeholder for a live access token on requests to *.googleapis.com.
  # Known limitation: the host stubs every token request, ID-token exchanges
  # (target_audience) included, so no real Google ID token can be had here,
  # e.g. to call private Cloud Run services. Java SDKs are not covered either:
  # JVMs ignore HTTPS_PROXY and the system CA bundle.
  local gcp_adc="/etc/iron-proxy/gcp-stub-adc.json"
  local gsutil_boto="/etc/iron-proxy/gsutil.boto"
  local fqdn host suffix proxy_url="" gcp_project=""
  # Prefer the Tailscale MagicDNS name, since scp will go over Tailscale SSH.
  fqdn=$(tailscale status --self --json 2>/dev/null | jq -r '.Self.DNSName | rtrimstr(".")' 2>/dev/null) || true
  if [[ -n ${fqdn:-} && $fqdn != null ]]; then
    host=$fqdn
    suffix=${fqdn#*.}
  else
    host=$(hostname)
    suffix=""
  fi

  # The gateway address is machine-specific, so it is asked for once and then
  # read back from the apt proxy file this function writes.
  if [[ -f $apt_conf ]]; then
    proxy_url=$(sed -n 's/^Acquire::https::Proxy "\(.*\)";$/\1/p' "$apt_conf")
  fi

  if [[ ! -f $ca_dst ]]; then
    if [[ ! -t 0 ]]; then
      info "No TTY; skipping optional proxy setup. Run 'mise run bootstrap' interactively to configure it."
      return
    fi
    {
      heading "Optional: iron-proxy gateway"
      echo
      echo "Routes this machine's HTTP(S) traffic through the host's iron-proxy,"
      echo "which swaps placeholder credentials (GitHub, Google Cloud, OpenRouter)"
      echo "for the real ones on the way out, so none are stored here."
      echo "Requires iron-proxy (with a tunnel listener) and ets-iron on the host."
      echo
      echo "If GitHub or Google Cloud requests later fail with \"CONNECT tunnel"
      echo "failed, response 403\", ets-iron is not running on the host: start it"
      echo "there. HTTP 503 means the provider is not logged in on the host."
    } | gum style --border rounded --border-foreground "$pink" --padding "1 2"
    if ! gum confirm --default=false --affirmative "Configure" --negative "Skip" "Configure the proxy now?"; then
      info "Skipped proxy setup. Run 'mise run bootstrap' again to configure it later."
      return
    fi
    while [[ ! -f $ca_src ]]; do
      {
        heading "Proxy CA certificate needed"
        echo
        echo "Copy the iron-proxy CA onto this machine. From the Mac, run:"
        echo
        gum style --bold "  scp ~/.local/share/iron-proxy/iron-ca.crt ${USER}@${host}:iron-ca.crt"
      } | gum style --border rounded --border-foreground "$pink" --padding "1 2"
      if ! gum confirm --affirmative "Continue" --negative "Skip proxy setup" "Press enter once the file is in place."; then
        warn "Skipped proxy setup"
        return
      fi
      [[ -f $ca_src ]] || warn "File not found" path "$ca_src"
    done
    sudo install -m 0644 "$ca_src" "$ca_dst"
    sudo update-ca-certificates >/dev/null
    rm -f "$ca_src"
    info "Installed proxy CA" path "$ca_dst"
  fi

  if [[ -z $proxy_url ]]; then
    if [[ ! -t 0 ]]; then
      warn "No TTY to ask for the proxy gateway; skipping proxy setup."
      return
    fi
    local gateway port
    gateway=$(gum input --header "Proxy gateway hostname (the machine running iron-proxy)" \
      --placeholder "gateway${suffix:+.$suffix}") || { warn "Skipped proxy setup"; return; }
    [[ -n $gateway ]] || { warn "No gateway given; skipped proxy setup"; return; }
    # A bare hostname gets this tailnet's MagicDNS suffix.
    [[ $gateway == *.* || -z $suffix ]] || gateway="$gateway.$suffix"
    port=$(gum input --header "iron-proxy tunnel listener port" --value "3128") || { warn "Skipped proxy setup"; return; }
    proxy_url="http://${gateway}:${port}"
    info "Using proxy" url "$proxy_url"
  fi

  # The default Google Cloud project is machine-specific and optional. Like the
  # gateway, it is asked for once and then read back from a file this function
  # writes: the stub credentials, as their quota_project_id. To change it later,
  # delete that file and re-run 'mise run bootstrap' interactively.
  if [[ -f $gcp_adc ]]; then
    gcp_project=$(jq -r '.quota_project_id // empty' "$gcp_adc" 2>/dev/null) || gcp_project=""
  elif [[ -t 0 ]]; then
    while :; do
      gcp_project=$(gum input --header "Default Google Cloud project for gcloud and the SDKs (optional; leave empty for none)" \
        --placeholder "my-project") || gcp_project=""
      [[ -z $gcp_project || $gcp_project =~ ^[a-z][a-z0-9.:-]*[a-z0-9]$ ]] && break
      warn "Not a valid Google Cloud project ID" project "$gcp_project"
    done
  else
    info "No TTY; writing the Google Cloud stubs without a default project" path "$gcp_adc"
  fi

  # With a project, client libraries also send it as X-Goog-User-Project, which
  # many APIs require for user credentials such as the host's gcloud login.
  write_root_file "$gcp_adc" "$(jq -n --arg project "$gcp_project" \
    '{type: "authorized_user", client_id: "stub", client_secret: "stub", refresh_token: "stub"}
     + if $project == "" then {} else {quota_project_id: $project} end')" || true

  # gsutil ignores CLOUDSDK_AUTH_ACCESS_TOKEN and reads credentials only from
  # boto config, so it gets its own stub refresh token (via BOTO_CONFIG below).
  write_root_file "$gsutil_boto" "$(cat <<EOF2
[Credentials]
gs_oauth2_refresh_token = stub
EOF2
)" || true

  # Project variables are exported only when a default project was given.
  # CLOUDSDK_CORE_PROJECT outranks 'gcloud config set project' (gcloud warns
  # when that happens), while --project still wins. Each value starts with a
  # newline so that it adds lines to the files below, or nothing.
  local project_profile="" project_env=""
  if [[ -n $gcp_project ]]; then
    printf -v project_profile '\nexport CLOUDSDK_CORE_PROJECT="%s"\nexport GOOGLE_CLOUD_PROJECT="%s"' "$gcp_project" "$gcp_project"
    printf -v project_env '\nCLOUDSDK_CORE_PROJECT=%s\nGOOGLE_CLOUD_PROJECT=%s' "$gcp_project" "$gcp_project"
  fi

  write_root_file "$apt_conf" "$(cat <<EOF2
Acquire::http::Proxy "${proxy_url}";
Acquire::https::Proxy "${proxy_url}";
EOF2
)" || true

  # Login shells: bash, and zsh via /etc/zsh/zprofile -> /etc/profile.
  write_root_file /etc/profile.d/proxy.sh "$(cat <<EOF2
export HTTP_PROXY="${proxy_url}"
export HTTPS_PROXY="${proxy_url}"
export NO_PROXY="${no_proxy}"
export http_proxy="\$HTTP_PROXY"
export https_proxy="\$HTTPS_PROXY"
export no_proxy="\$NO_PROXY"
export NODE_USE_SYSTEM_CA=1
export UV_SYSTEM_CERTS=1
export NODE_USE_ENV_PROXY=1
export SSL_CERT_FILE="/etc/ssl/certs/ca-certificates.crt"
export REQUESTS_CA_BUNDLE="/etc/ssl/certs/ca-certificates.crt"
# grpcio (Python gRPC) ignores SSL_CERT_FILE and ships its own roots.
export GRPC_DEFAULT_SSL_ROOTS_FILE_PATH="/etc/ssl/certs/ca-certificates.crt"
# Placeholders that iron-proxy swaps for the real secrets on the way out.
# The guest never holds the real tokens. "CONNECT tunnel failed, response 403"
# on GitHub or Google hosts means ets-iron is not running on the host.
export GITHUB_TOKEN="__secret_github_token"
export GH_TOKEN="__secret_github_token"
export MISE_GITHUB_TOKEN="__secret_github_token"
export OPENROUTER_KEY="__secret_openrouter_key"
# Google Cloud: client libraries trade the stub credentials for the placeholder,
# gcloud and bq send it as is, and gsutil reads its stub from BOTO_CONFIG.
# gcloud, gsutil and bq bundle a CA list that lacks the proxy CA.
export GOOGLE_APPLICATION_CREDENTIALS="${gcp_adc}"
export CLOUDSDK_AUTH_ACCESS_TOKEN="__secret_gcloud_token"
export CLOUDSDK_CORE_CUSTOM_CA_CERTS_FILE="/etc/ssl/certs/ca-certificates.crt"
export BOTO_CONFIG="${gsutil_boto}"${project_profile}
EOF2
)" || true

  # systemd user manager, so the dev.mise.* units and what they spawn inherit it.
  if write_root_file /etc/environment.d/50-proxy.conf "$(cat <<EOF2
HTTP_PROXY=${proxy_url}
HTTPS_PROXY=${proxy_url}
NO_PROXY=${no_proxy}
http_proxy=${proxy_url}
https_proxy=${proxy_url}
no_proxy=${no_proxy}
NODE_USE_SYSTEM_CA=1
UV_SYSTEM_CERTS=1
NODE_USE_ENV_PROXY=1
SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
REQUESTS_CA_BUNDLE=/etc/ssl/certs/ca-certificates.crt
GRPC_DEFAULT_SSL_ROOTS_FILE_PATH=/etc/ssl/certs/ca-certificates.crt
GITHUB_TOKEN=__secret_github_token
GH_TOKEN=__secret_github_token
MISE_GITHUB_TOKEN=__secret_github_token
OPENROUTER_KEY=__secret_openrouter_key
GOOGLE_APPLICATION_CREDENTIALS=${gcp_adc}
CLOUDSDK_AUTH_ACCESS_TOKEN=__secret_gcloud_token
CLOUDSDK_CORE_CUSTOM_CA_CERTS_FILE=/etc/ssl/certs/ca-certificates.crt
BOTO_CONFIG=${gsutil_boto}${project_env}
EOF2
)"; then
    systemctl --user daemon-reload
  fi

  # Docker daemon pulls images itself, so it needs the proxy too.
  if write_root_file /etc/systemd/system/docker.service.d/http-proxy.conf "$(cat <<EOF2
[Service]
Environment="HTTP_PROXY=${proxy_url}"
Environment="HTTPS_PROXY=${proxy_url}"
Environment="NO_PROXY=${no_proxy}"
EOF2
)"; then
    sudo systemctl daemon-reload
    sudo systemctl restart docker
    info "Restarted docker with proxy settings"
  fi
}
proxy_setup

paseo_post() {
  if ! status=$(tailscale status --self --json 2>/dev/null); then
    err "Expected Tailscale to be running but it was not. Boostrap script may be broken."
    return
  fi

  status=$(tailscale status --self --json)
  fqdn=$(jq -r '.Self.DNSName | rtrimstr(".")' <<<"$status")
  host=${fqdn%%.*}
  
  hostnames=$(jq -cn --arg h "$host" --arg f "$fqdn" '[$h, $f]')
  origins=$(jq -cn --arg f "$fqdn" '["https://app.paseo.sh", "https://\($f)"]')
  
  # Loopback only: the tailnet reaches Paseo through `tailscale serve` (the
  # paseo-tailscale unit), never by binding the tailnet IP directly.
  paseo daemon config set daemon.listen "127.0.0.1:6767" >/dev/null
  paseo daemon config set daemon.hostnames "$hostnames" >/dev/null
  paseo daemon config set daemon.cors.allowedOrigins "$origins" >/dev/null
  paseo daemon config set features.webUi.enabled true >/dev/null
  paseo daemon restart >/dev/null 2>&1 || true
}
paseo_post

# Units are declared with `start = false` because their binaries come from
# [tools], which mise installs after it writes the units. Start them here.
start_services() {
  local units=(
    dev.mise.opencode.service
    dev.mise.paseo.service
    dev.mise.opencode-tailscale.service
    dev.mise.paseo-tailscale.service
    dev.mise.pitchfork-tailscale.service
    dev.mise.pi-roam.service
    dev.mise.pi-roam-tailscale.service
  )
  if systemctl --user start "${units[@]}"; then
    info "Started systemd user units" units "${units[*]}"
  else
    err "Failed to start systemd user units" units "${units[*]}"
  fi
}
start_services

# Offer to log in to each agent harness, one at a time. Skips any that are
# already logged in, and the whole step when there is no TTY to prompt on.
harness_logins() {
  if [[ ! -t 0 ]]; then
    info "No TTY; skipping harness logins. Run 'mise run bootstrap' interactively to log in."
    return
  fi

  if command -v claude >/dev/null; then
    if claude auth status --json 2>/dev/null | jq -e '.loggedIn' >/dev/null 2>&1; then
      info "Claude Code already logged in"
    elif gum confirm --affirmative "Log in" --negative "Skip" "Log in to Claude Code now?"; then
      claude auth login || warn "Claude Code login failed. Run 'claude auth login' to retry."
    else
      info "Skipped Claude Code login. Run 'claude auth login' later."
    fi
  fi

  if command -v opencode >/dev/null; then
    if opencode auth list --format json 2>/dev/null \
        | jq -e 'any(.[]; .id == "openai" and (.connections | length > 0))' >/dev/null 2>&1; then
      info "OpenCode already logged in to OpenAI"
    elif gum confirm --affirmative "Log in" --negative "Skip" "Log in to OpenAI in OpenCode now?"; then
      opencode auth login openai || warn "OpenCode login failed. Run 'opencode auth login openai' to retry."
    else
      info "Skipped OpenCode login. Run 'opencode auth login openai' later."
    fi
  fi
}
harness_logins

print_tailscale() {
  if ! status=$(tailscale status --self --json 2>/dev/null); then
    err "Expected Tailscale to be running but it was not. Boostrap script may be broken."
    return
  fi

  fqdn=$(jq -r '.Self.DNSName | rtrimstr(".")' <<<"$status")
  ipv4=$(jq -r '.TailscaleIPs[] | select(test("^[0-9.]+$"))' <<<"$status")
  host=${fqdn%%.*}

  {
    heading "Tailscale node"
    kv "name" "$fqdn"
    kv "ipv4" "$ipv4"
    echo
    heading "Bookmark these"
    kv "Paseo"    "https://${fqdn}"
    kv "OpenCode" "https://${fqdn}:49374"
    kv "Pitchfork" "https://${fqdn}:3120"
    kv "pi-roam"  "https://${fqdn}:8799"
    echo
    heading "SSH (Tailscale SSH, no keys needed)"
    kv "" "ssh ${USER}@${host}"
  } | gum style --border rounded --border-foreground "$pink" --padding "1 2"
}
print_tailscale

# Last step: reboot if something above set reboot_needed, but only with
# approval. Today the only trigger is tmp_on_disk: masking tmp.mount takes
# effect at boot, and /tmp cannot be unmounted live. Keep the user-facing
# message generic so other steps can set the flag without changing it.
maybe_reboot() {
  [[ $reboot_needed == 1 ]] || return 0
  if [[ ! -t 0 ]]; then
    warn "A reboot is required to finish setup. Reboot when convenient."
    return 0
  fi
  echo
  if gum confirm --default=false --affirmative "Reboot now" --negative "Later" \
      "A reboot is required to finish setup. Reboot now?"; then
    info "Rebooting"
    sudo systemctl reboot
  else
    warn "Skipped reboot. Setup finishes after the next reboot."
  fi
}
maybe_reboot
