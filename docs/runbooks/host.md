# Runbook: alertas de host

Alertas das VMs (`host=primary` ou `secondary`), dos certificados do Traefik e dos
aparelhos da tailnet. Regras em `deploy/primary/prometheus/rules/host.yml` e `tailnet.yml`.

## HostDiskFilling / HostDiskWillFill

**O que significa:** o disco de 10 GB passou de 80%, ou a tendência das últimas 6 h o enche
em menos de 24 h. A 85% o healthcheck externo também falha.

1. `make ssh HOST=mgdn-<papel>` e `df -h /`.
2. Onde está o espaço: `sudo docker system df` e `sudo du -xh / --max-depth=3 | sort -h | tail -20`.
3. Suspeitos conhecidos:
   - imagens antigas: `sudo docker image prune -af` (o GitOps já faz isso a cada deploy);
   - logs do Blocky: o volume `mgdn_blocky-logs` cresce com a retenção configurada;
   - journal e cache do apt: `sudo systemctl start mgdn-maintenance.service`;
   - Prometheus: limitado a 1 GB (`--storage.tsdb.retention.size`).

## HostMemoryLow / HostOOMKill

**O que significa:** menos de 100 MB de RAM disponível por 10 min, ou o OOM killer matou um
processo. Em geral, é um container batendo no próprio `mem_limit`.

1. Qual container: `sudo docker stats --no-stream` e
   `sudo docker inspect -f '{{.Name}} {{.State.OOMKilled}}' $(sudo docker ps -aq)`.
2. `sudo journalctl -k --since -1h | grep -i oom` mostra o processo morto.
3. Se o limite ficou pequeno para o uso real, aumente o `mem_limit` em
   `deploy/<papel>/compose.yaml` por PR. A soma dos limites precisa caber na VM.
4. Se um app vaza memória, o `restart: unless-stopped` e o self-heal seguram enquanto você
   investiga. Se o self-heal recoloca o container em loop, chega também o
   `GitOpsSelfHealFlapping`.

## TLSCertExpiringSoon

**O que significa:** um certificado vence em menos de 14 dias. O Traefik renova com 30 dias
de folga, então a renovação por DNS-01 está falhando.

1. `make logs SERVICE=traefik | grep -i -E 'acme|cloudflare|error'`.
2. Causa mais provável: o token da Cloudflare venceu ou perdeu a permissão `DNS:Edit` em
   `mgdn.com.br`. Gere outro e grave com `make secrets-set ROLE=primary KEY=CLOUDFLARE_DNS_TOKEN`
   (ADR 0014). O GitOps reinicia o Traefik quando o token muda.
3. Também acontece com o limite semanal do Let's Encrypt, depois de muitas recriações da VM
   sem o backup do `acme.json`.

## TailnetNodeStale

**O que significa:** um aparelho não aparece na tailnet há mais de 30 dias. Não é urgente; o
aviso repete uma vez por semana.

- Se o aparelho não é mais usado: `make tailnet-nodes` e, na principal,
  `headscale nodes delete -i <id>`. O alerta some na próxima coleta.
- Se é usado (ex.: um notebook guardado), basta conectá-lo uma vez.

## HomeDdnsStale

**O que significa:** o hostname em `HOME_DDNS_HOST` não resolve para um IPv4 público há mais
de 1 h. Ainda não quebrou nada: o allowlist mantém o último IP. Quando a operadora trocar o
IP de casa, a casa perde o DNS das duas VMs e cai no DNS reserva, sem bloqueio. Em
13/12/2026 isso aconteceu 6 dias depois de o hostname do No-IP expirar.

1. `dig mg-<...>.ddnsking.com @1.1.1.1`: `NOERROR` sem resposta indica hostname expirado.
   Confirme-o em <https://my.noip.com>. Se o hostname existe, mas o IP não atualiza, o
   culpado é o cliente DDNS do roteador.
2. Se o IP de casa já mudou (`dig +short myip.opendns.com @resolver1.opendns.com` em casa,
   comparado com `make allowlist`), libere-o na mão nas duas VMs até o DDNS voltar:
   `echo <ip> | sudo tee /var/lib/mgdn-platform/home_ip && sudo systemctl start mgdn-allowlist`.
3. Para não depender do No-IP: "DDNS de casa pela Cloudflare" no README.

## EgressMonthlyHigh / EgressDailyHigh

Tráfego de saída da VM pela `eth0` acima de 20 GB em 30 dias, ou de 3 GB em 24 h. O normal
medido hoje (8 dias, sem exit node) é de ~0,035 GB por dia em cada VM, no máximo 2 MB por hora,
ou ~1 GB por mês. O backup horário para o Object Storage em br-se1 passa pela `eth0` e está
incluído nessa base. Os limites (20 GB e 3 GB) ficam bem acima dela, mas são provisórios:
ajuste-os (em `prometheus/rules/host.yml`) quando souber a franquia e o preço do GB da Magalu
Cloud.

O backup é um `tar` completo a cada hora, sem deduplicação: cada MB de backup soma ~0,7 GB por
mês. Quando o FreshRSS e o Linkding crescerem, a base sobe junto; um backup de ~28 MB já
consome os 20 GB mensais. Nesse caso, o alerta é um aviso útil, não um incidente.

1. Veja de onde vem: `make ssh` e `sudo docker stats --no-stream`, ou o gráfico de rede do
   node-exporter no Grafana.
2. Causas comuns: um exit node ligado esquecido, um download ou backup grande, ou um
   serviço público respondendo a varredura.
3. Se for uso legítimo (viagem), nada a fazer. Se o volume ficou alto de forma permanente,
   reavalie o custo antes do mês fechar.
