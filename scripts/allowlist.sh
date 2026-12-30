#!/usr/bin/env bash
# Allowlist de origem da VM (ADR 0019). O Security Group deixa as portas 22 e 53
# abertas; quem filtra é esta tabela nftables, recriada a cada execução numa única
# transação (sem janela aberta). Executado no boot (antes do Docker) e pelo
# mgdn-allowlist.timer a cada 2 min.
#
# - DNS (53): a faixa de onde a operadora sorteia o IP de casa (HOME_DNS_CIDRS), com
#   limite de consultas por IP, para a troca de IP não derrubar a casa. O IP exato de
#   casa e os CIDRs extras passam sem limite.
# - SSH (22): só o IP exato de casa e os CIDRs extras. O IP de casa vem do DDNS
#   (HOME_DDNS_HOST), se houver, ou da tailnet (HOME_TAILNET_NODES); sem nenhum dos
#   dois, fica o último IP válido.
#
# Falha fechada: sem nenhuma origem conhecida, ninguém passa.
set -euo pipefail

# shellcheck source=/dev/null
source /etc/mgdn-platform/env
# Segredos decifrados pelo gitops-sync (ADR 0014); têm precedência sobre o env.
# shellcheck source=/dev/null
[[ ! -f /etc/mgdn-platform/secrets.env ]] || source /etc/mgdn-platform/secrets.env
# shellcheck source=/dev/null
[[ ! -f /opt/mgdn-platform/deploy/common/platform.env ]] || source /opt/mgdn-platform/deploy/common/platform.env
state=/var/lib/mgdn-platform/home_ip
querylog_dir=/var/lib/docker/volumes/mgdn_blocky-logs/_data
mkdir -p "${state%/*}"

log() { echo "[allowlist] $*"; }

if [[ -z "${HOME_DDNS_HOST:-}${HOME_TAILNET_NODES:-}${HOME_DNS_CIDRS:-}${EXTRA_ALLOWED_CIDRS:-}" ]]; then
  log "nenhuma origem configurada; allowlist do host desativado"
  exit 0
fi

is_public_ipv4() {
  [[ "$1" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] &&
    [[ ! "$1" =~ ^(0|10|127)\.|^169\.254\.|^192\.168\.|^172\.(1[6-9]|2[0-9]|3[01])\.|^100\.(6[4-9]|[7-9][0-9]|1[01][0-9]|12[0-7])\. ]]
}

# tailnet_ip <aparelho>: IPv4 público de onde o aparelho fala direto com esta VM. Vem
# de um handshake WireGuard autenticado, não de algo que o aparelho declara. Vazio se
# estiver offline ou só pelo relay (DERP).
tailnet_ip() {
  timeout 20 tailscale ping -c 5 --timeout 3s "$1" 2>/dev/null |
    sed -nE 's/.* via (([0-9]{1,3}\.){3}[0-9]{1,3}):[0-9]+ .*/\1/p' | head -1 || true
}

# silent <ip>: nenhuma consulta DNS desse IP nos últimos 30 min, pelo querylog do Blocky.
silent() {
  local since f files=()
  since=$(date -d '-30 min' '+%F %T')
  for f in "$querylog_dir/$(date -d '-30 min' +%F)_ALL.log" "$querylog_dir/$(date +%F)_ALL.log"; do
    [[ -f "$f" ]] && files+=("$f")
  done
  ((${#files[@]})) || return 0
  ! awk -F'\t' -v t="$since" -v ip="$1" '$1 >= t && $2 == ip { found = 1; exit } END { exit !found }' "${files[@]}"
}

previous=$(cat "$state" 2>/dev/null || true)
ddns_ok=false
if [[ -n "${HOME_DDNS_HOST:-}" ]]; then
  # Direto no 1.1.1.1: evita cache do resolvedor da VM e respeita o TTL curto do DDNS.
  resolved=$(dig +short +time=3 +tries=2 A "$HOME_DDNS_HOST" @1.1.1.1 | tail -1 || true)
  if is_public_ipv4 "$resolved"; then
    if [[ "$resolved" != "$previous" ]]; then
      log "IP de casa: ${previous:-<nenhum>} -> $resolved"
      echo "$resolved" >"$state"
    fi
    ddns_ok=true
  else
    log "AVISO: $HOME_DDNS_HOST não resolveu para um IPv4 público ('${resolved}'); mantendo ${previous:-<nenhum>}"
  fi
fi

# Sem DDNS, o IP de casa é o de onde um aparelho de casa (ex.: o notebook) fala com a
# VM pela tailnet. Fora de casa ele aparece com outro IP, então só troca quando o IP
# atual parou de consultar o DNS: foi a operadora que mudou o IP de casa.
if ! $ddns_ok && [[ -n "${HOME_TAILNET_NODES:-}" ]]; then
  for node in ${HOME_TAILNET_NODES//,/ }; do
    seen=$(tailnet_ip "$node")
    if ! is_public_ipv4 "$seen" || [[ "$seen" == "$previous" ]]; then continue; fi
    if silent "$previous"; then
      log "IP de casa: ${previous:-<nenhum>} -> $seen (visto pelo $node na tailnet; o anterior está sem consultas há 30 min)"
      echo "$seen" >"$state"
      break
    fi
  done
fi

home_ip=$(cat "$state" 2>/dev/null || true)
extra=${EXTRA_ALLOWED_CIDRS:-}
ranges=${HOME_DNS_CIDRS:-}
elements=$(echo "$home_ip ${extra//,/ }" | xargs | tr ' ' ',')
dns_elements=$(echo "${ranges//,/ }" | xargs | tr ' ' ',')
iface=$(ip route show default | awk '{print $5; exit}')

# Na faixa, cada IP tem um limite de pacotes DNS; o excedente é descartado. O pico
# da casa foi ~40 consultas/s (querylog, dez/2026), então o limite só pesa para um
# vizinho da operadora usando o resolvedor, ou para um ataque de amplificação que
# forje um IP da faixa.
nft -f - <<EOF
table inet mgdn_allowlist
delete table inet mgdn_allowlist
table inet mgdn_allowlist {
  set allowed {
    type ipv4_addr
    flags interval
    ${elements:+elements = { $elements }}
  }
  set dns_ranges {
    type ipv4_addr
    flags interval
    ${dns_elements:+elements = { $dns_elements }}
  }
  set dns_rate {
    type ipv4_addr
    size 4096
    flags dynamic,timeout
    timeout 1m
  }
  # SSH e DNS atendidos direto pelo host (docker-proxy). Métricas (4000 Blocky,
  # 9093 Alertmanager, 9100 node-exporter) nunca pela interface pública: só tailnet.
  chain input {
    type filter hook input priority filter - 10; policy accept;
    iifname "$iface" tcp dport { 4000, 9093, 9100 } drop
    iifname "$iface" meta l4proto { tcp, udp } th dport 22 ip saddr != @allowed drop
    iifname "$iface" meta l4proto { tcp, udp } th dport 53 jump dns
  }
  # Portas publicadas pelo Docker (após o DNAT)
  chain forward {
    type filter hook forward priority filter - 10; policy accept;
    iifname "$iface" tcp dport { 4000, 9093, 9100 } drop
    iifname "$iface" meta l4proto { tcp, udp } th dport 53 jump dns
  }
  chain dns {
    ip saddr @allowed return
    ip saddr @dns_ranges update @dns_rate { ip saddr limit rate over 60/second burst 300 packets } drop
    ip saddr @dns_ranges return
    drop
  }
}
EOF

[[ -z "$elements$dns_elements" ]] && log "AVISO: nenhuma origem conhecida — DNS e SSH bloqueados para todos (falha fechada)"
exit 0
