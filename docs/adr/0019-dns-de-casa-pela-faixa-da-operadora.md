# 0019. DNS de casa pela faixa da operadora

- **Status:** aceita
- **Data:** 2026-12-30

## Contexto

A porta 53 pública só aceitava o IP exato de casa. Esse IP vinha de um hostname do No-IP
(`HOME_DDNS_HOST`) ou, quando ele não resolvia, do IP de onde o notebook (`pop-os`) falava
com a VM pela tailnet (PR #107).

O hostname do No-IP expirou em 07/12: no plano gratuito, ele expira se não for confirmado
a cada 30 dias. Depois disso, a operadora trocou o IP de casa três vezes em 17 dias, e a
casa ficou sem DNS duas vezes:

- **13/12:** um dia inteiro, até a correção manual;
- **30/12:** das 00:30 às 12:27. O IP mudou com o notebook desligado, e em standby o
  Tailscale também não roda. A casa só voltou quando o notebook foi ligado.

Os cinco IPs de casa vistos até hoje (`.129`, `.111`, `.6`, `.82` e o do último login no
No-IP, `.150`) estão todos na mesma /24. A operadora sorteia só o último octeto.

## Alternativas consideradas

| Opção | Por que não |
|---|---|
| **Renovar o No-IP** | Volta a expirar a cada 30 dias, a menos que seja confirmado à mão. Além disso, nada em casa atualiza o hostname hoje. |
| **DDNS na Cloudflare** (`scripts/home-ddns.sh`) | Precisa de um Linux sempre ligado em casa, e não temos. O modem só fala com o No-IP e o DynDNS. |
| **Aparelho sempre ligado em `HOME_TAILNET_NODES`** | O mesmo requisito, e a casa ainda fica até 30 min sem DNS a cada troca de IP. |
| **Porta 53 aberta para todos, com limite** | Vira um resolvedor aberto: listas de abuso, varreduras e amplificação contra qualquer IP da internet. |
| **Faixa da operadora na porta 53, com limite por IP** | **Escolhida.** Não depende de nenhum aparelho nem de serviço externo, e a troca de IP dentro da faixa não derruba nada. |

## Decisão

- A faixa fica no segredo `HOME_DNS_CIDRS` (hoje uma /24). O `secrets.sh check` recusa
  faixas maiores que uma /16.
- **A faixa vale só para a porta 53**, com limite por IP de origem: 60 pacotes/s, com rajada
  de 300. O pico da casa foi ~40 consultas/s (querylog de dez/2026).
- O IP exato de casa e os `EXTRA_ALLOWED_CIDRS` continuam sem limite.
- **O SSH (22) continua só no IP exato**, que ainda segue o notebook pela tailnet. O SSH
  normal passa pela tailnet, e o IP exato só importa no break-glass.
- O hostname do No-IP saiu dos segredos, junto com o item dele no checklist mensal. O
  suporte a `HOME_DDNS_HOST` continua no `allowlist.sh`, para o DDNS da Cloudflare, se um dia
  houver um computador sempre ligado em casa.

## Consequências

- **Positivas:**
  - a troca de IP pela operadora não derruba mais a casa, nem com o notebook desligado;
  - sem tarefa mensal de confirmar o No-IP.
- **Negativas:**
  - uns 250 vizinhos da mesma operadora conseguem usar o resolvedor. O limite por IP impede
    que isso vire abuso ou amplificação relevante: no máximo ~60 respostas/s por IP forjado.
  - se a operadora mudar a casa para outra faixa, o DNS cai até `HOME_DNS_CIDRS` ser
    atualizado. O alerta de casa sem consultas (`home_queries_30m=0`, no healthcheck) avisa.
    Enquanto o notebook estiver na tailnet, o IP exato segue sozinho e cobre a casa.
