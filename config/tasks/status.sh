#!/usr/bin/env bash
#MISE description="Show this Tailscale node and the services it serves, with live state"

# One summary for the bootstrap task, the login MOTD (/etc/update-motd.d/60-devbox,
# declared in config.toml) and 'mise run status'.
#
# Nothing is listed here by hand. The services are the dev.mise.*-tailscale
# systemd user units from config.toml, each running one 'tailscale serve':
#   - systemd says which serves exist, their label (the unit Description after
#     "Tailscale Serve - ") and whether they and their backing unit
#     (dev.mise.<name>.service, when there is one) are running;
#   - 'tailscale serve status --json' says what is really being served, and at
#     which URL.
# The two are joined on the local backend port: the last argument of the
# unit's ExecStart, and the Proxy target in the serve status.

set -euo pipefail

pink=212 grey=240 green=42 yellow=214 red=196

# The gum calls below write into pipes and command substitutions, where gum
# drops colour by itself. Keep colour when the summary is going to a terminal;
# the MOTD hook, whose output is a file, sets CLICOLOR_FORCE itself.
if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
  export CLICOLOR_FORCE=1
fi

heading() { gum style --foreground "$pink" --bold "$1"; }
kv()      { printf '  %s  %s\n' "$(gum style --foreground "$grey" --width 10 "$1")" "$(gum style --bold "$2")"; }

# row COLOUR LABEL VALUE [NOTE]: one service line with a state dot.
label_width=10
row() {
  local colour=$1 label=$2 value=$3 note=${4:-}
  printf '  %s %s  %s%s\n' \
    "$(gum style --foreground "$colour" "●")" \
    "$(gum style --foreground "$grey" --width "$label_width" "$label")" \
    "$(link "$value" "$(gum style --bold "$value")")" \
    "${note:+  $(gum style --foreground "$colour" "$note")}"
}

# link TEXT: wrap an http(s) URL in an OSC 8 hyperlink, so terminals make it
# clickable without having to guess where the URL ends. Terminals that do not
# know OSC 8 ignore it. Only done when colour is on, so piped output stays plain.
link() {
  if [[ -n ${CLICOLOR_FORCE:-} && $1 == http?(s)://* ]]; then
    printf '\e]8;;%s\e\\%s\e]8;;\e\\' "$1" "$2"
  else
    printf '%s' "$2"
  fi
}

# backend_port TARGET: the port of a serve target such as "6767",
# "localhost:6767" or "http://127.0.0.1:6767/path".
backend_port() {
  local t=${1#*://}
  t=${t%%/*}
  printf '%s' "${t##*:}"
}

if ! node=$(tailscale status --self --json 2>/dev/null); then
  gum log --structured --level error "Tailscale is not running; no services to show." >&2
  exit 1
fi
fqdn=$(jq -r '.Self.DNSName | rtrimstr(".")' <<<"$node")
ipv4=$(jq -r '.TailscaleIPs[] | select(test("^[0-9.]+$"))' <<<"$node")
host=${fqdn%%.*}

# collect: fill rows (one per serve unit), other (serves with no unit) and
# settled (1 when every unit is active and being served).
declare -A served=() backend_of=() claimed=()
rows=() other=() settled=1   # rows are colour<TAB>label<TAB>value<TAB>note
collect() {
  # What Tailscale is serving right now: backend port -> public URL. Serves run
  # in the foreground (as the units do) sit under .Foreground, ones started with
  # --bg at the top level, so read both.
  served=() backend_of=()
  serve_json=$(tailscale serve status --json 2>/dev/null) || serve_json='{}'
  while IFS=$'\t' read -r proxy scheme hostport path; do
    [[ -n $proxy ]] || continue
    port=${hostport##*:}
    url="$scheme://${hostport%:*}"
    if ! { [[ $scheme == https && $port == 443 ]] || [[ $scheme == http && $port == 80 ]]; }; then
      url+=":$port"
    fi
    [[ $path == / ]] || url+=$path
    key=$(backend_port "$proxy")
    served[$key]=$url
    backend_of[$key]=${proxy#*://}
  done < <(jq -r '
    def webs:
      (.TCP // {}) as $tcp
      | (.Web // {}) | to_entries[]
      | .key as $hostport
      | (if ($tcp[$hostport | split(":") | last].HTTP // false) then "http" else "https" end) as $scheme
      | (.value.Handlers // {}) | to_entries[]
      | select(.value.Proxy != null)
      | [.value.Proxy, $scheme, $hostport, .key] | @tsv;
    (., (.Foreground // {} | .[])) | webs' <<<"$serve_json" 2>/dev/null || true)

  # Every serve systemd knows about, running or not.
  rows=() claimed=() settled=1
  while read -r unit _; do
    [[ -n $unit ]] || continue
    description="" active="" exec_start="" backing_load="" backing_active=""
    while IFS='=' read -r prop value; do
      case $prop in
        Description) description=$value ;;
        ActiveState) active=$value ;;
        ExecStart)   exec_start=$value ;;
      esac
    done < <(systemctl --user show "$unit" -p Description -p ActiveState -p ExecStart 2>/dev/null)

    name=${unit#dev.mise.}
    name=${name%-tailscale.service}
    label=${description#Tailscale Serve - }
    [[ -n $label ]] || label=$name

    key=""
    if [[ $exec_start =~ argv\[\]=([^\;]*) ]]; then
      read -ra argv <<<"${BASH_REMATCH[1]}"
      key=$(backend_port "${argv[-1]}")
      claimed[$key]=1
    fi

    while IFS='=' read -r prop value; do
      case $prop in
        LoadState)   backing_load=$value ;;
        ActiveState) backing_active=$value ;;
      esac
    done < <(systemctl --user show "dev.mise.$name.service" -p LoadState -p ActiveState 2>/dev/null)

    url=""
    [[ -z $key ]] || url=${served[$key]:-}
    [[ $active == active && -n $url ]] || settled=0
    if [[ $active == activating ]]; then
      # Starting, or waiting out restart_sec after a failed start.
      rows+=("$yellow"$'\t'"$label"$'\t'"starting"$'\t'"serve unit is activating")
    elif [[ $active != active ]]; then
      rows+=("$red"$'\t'"$label"$'\t'"down"$'\t'"serve unit is $active")
    elif [[ -z $url ]]; then
      rows+=("$yellow"$'\t'"$label"$'\t'"not serving"$'\t'"unit is active but Tailscale has no serve for it")
    elif [[ $backing_load == loaded && $backing_active != active ]]; then
      rows+=("$yellow"$'\t'"$label"$'\t'"$url"$'\t'"backend is $backing_active")
    else
      rows+=("$green"$'\t'"$label"$'\t'"$url"$'\t')
    fi
  done < <(systemctl --user list-unit-files 'dev.mise.*-tailscale.service' --no-legend --plain 2>/dev/null)

  # Serves that no unit accounts for, such as one started by hand.
  other=()
  for key in "${!served[@]}"; do
    [[ -n ${claimed[$key]:-} ]] || other+=("$green"$'\t'"${backend_of[$key]}"$'\t'"${served[$key]}"$'\t')
  done
}

# --wait SECONDS: keep re-reading until every serve is up, or the time runs
# out. The bootstrap task uses it, because units it has just started take a
# few seconds: 'tailscale serve' processes started together race for the serve
# config, and the losers exit and are restarted after restart_sec.
wait_secs=0
if [[ ${1:-} == --wait ]]; then
  wait_secs=${2:?--wait needs a number of seconds}
fi
deadline=$(( SECONDS + wait_secs ))
while :; do
  collect
  (( settled == 0 && SECONDS < deadline )) || break
  sleep 1
done

for r in "${rows[@]}" "${other[@]}"; do
  IFS=$'\t' read -r _ label _ <<<"$r"
  (( ${#label} <= label_width )) || label_width=${#label}
done

print_rows() {
  local r colour label value note
  for r in "$@"; do
    IFS=$'\t' read -r colour label value note <<<"$r"
    row "$colour" "$label" "$value" "$note"
  done
}

{
  heading "Tailscale node"
  kv "name" "$fqdn"
  kv "ipv4" "$ipv4"
  echo
  heading "Services"
  if (( ${#rows[@]} )); then
    print_rows "${rows[@]}"
  else
    echo "  none declared"
  fi
  if (( ${#other[@]} )); then
    echo
    heading "Other serves (no systemd unit)"
    print_rows "${other[@]}"
  fi
  echo
  heading "SSH (Tailscale SSH, no keys needed)"
  kv "" "ssh ${USER:-$(id -un)}@${host}"
} | gum style --no-strip-ansi --border rounded --border-foreground "$pink" --padding "1 2"
