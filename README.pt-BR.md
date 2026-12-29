# ntfy-agent-hooks

Envie uma notificação para o celular via [ntfy](https://ntfy.sh) quando um agente de código com IA terminar um turno, falhar ou estiver aguardando você. Agnóstico de agente, sem etapa de instalação além de copiar um único script:

- **Windows**: `ntfy-hook.ps1` (PowerShell 5.1, sem módulos externos; também funciona no `pwsh` 7 em qualquer sistema)
- **macOS / Linux / Git Bash**: `ntfy-hook.sh` (POSIX `sh`, requer `curl` e `jq`, `python3` ou `python`)

## Agentes Suportados

| Agente | Local da configuração | Eventos tratados |
|---|---|---|
| Claude Code (`claude`) | `~/.claude/settings.json` | `Stop` (done), `Notification` (`permission_prompt`, `agent_needs_input`, `elicitation_dialog` -> attention) |
| Cursor (`cursor`) | `~/.cursor/hooks.json` | `stop` (`completed` -> done, `error` -> error) |
| Grok Build (`grok`) | `~/.grok/hooks/*.json` | `Stop` (done), `StopFailure` (error), `Notification` (attention) |
| Antigravity (`agy`) | `~/.gemini/config/hooks.json` | `Stop` (`ERROR`, `MAX_INVOCATIONS`, `MAX_FORCED_INVOCATIONS`, `MAX_TOKEN_BUDGET_EXCEEDED` -> error; caso contrário done) |
| Gemini CLI (`gemini`) | `~/.gemini/settings.json` | `AfterAgent` (done), `Notification` (attention) |
| Codex (`codex`) | `~/.codex/hooks.json` | `Stop` (done), `PermissionRequest` (attention) |

Veja [examples/](examples/) para snippets de configuração prontos para cada agente.

## Início Rápido

1. Copie `ntfy-hook.ps1` (Windows) ou `ntfy-hook.sh` (macOS/Linux) para o seu diretório pessoal (ex.: `C:\Users\YOUR_USER\ntfy-hook.ps1` ou `~/ntfy-hook.sh`).
2. Copie `config.example.json` para `~/.ntfy-agent-hooks.json` (`%USERPROFILE%\.ntfy-agent-hooks.json` no Windows) e configure seu `topic` (e `server` / `token` se usar um servidor ntfy privado):

```json
{
  "server": "https://ntfy.sh",
  "topic": "my-agents",
  "token": "tk_example",
  "idle_seconds": 120,
  "priority": { "done": 3, "attention": 4, "error": 4 },
  "agents": ["claude", "cursor", "grok", "agy", "gemini", "codex"]
}
```

3. Adicione a entrada de hook de `examples/<agent>.json` ao arquivo de configuração do seu agente.

## Configuração

Caminho do arquivo de configuração: `NTFY_AGENT_CONFIG` se definido, caso contrário `~/.ntfy-agent-hooks.json`. Variáveis de ambiente sobrescrevem os valores do arquivo:

| Chave | Variável de ambiente | Padrão |
|---|---|---|
| `server` | `NTFY_AGENT_SERVER` | `https://ntfy.sh` |
| `topic` | `NTFY_AGENT_TOPIC` | *(obrigatório)* |
| `token` | `NTFY_AGENT_TOKEN` | *(nenhum)* |
| `idle_seconds` | `NTFY_AGENT_IDLE` | `120` |
| `priority` | — | `{"done":3,"attention":4,"error":4}` |
| `agents` | — | todos os agentes |
| `include_title` | `NTFY_AGENT_INCLUDE_TITLE` (`1`/`0`) | `false` |

`token` também pode ser `"file:<caminho>"` para ler o token de um arquivo (com espaços removidos).

`include_title: true` acrescenta o título da conversa ao corpo (`meu-projeto · Corrigir login`, até 80
caracteres). Funciona no Claude Code (o título vem da transcrição da sessão); nos outros agentes, só se o
payload do hook trouxer um campo `conversation_title` ou `session_title`. Desligado por padrão, porque o
título é conteúdo da conversa enviado ao seu servidor ntfy.

## Execuções automáticas

Execuções sem interface disparam os mesmos hooks das suas sessões (por exemplo, uma ferramenta que consulta `claude -p "/usage"`), e o hook não consegue diferenciar uma da outra. Para silenciá-las:

- `NTFY_AGENT_SKIP=1` no ambiente dessa execução (o hook sai sem enviar), ou
- no Claude Code, `claude -p ... --settings '{"disableAllHooks": true}'`, que desliga todos os hooks daquela execução.

## Controle de Inatividade e Deduplicação

- **Controle de inatividade (idle gate)**: ignora notificações se o tempo sem uso de teclado/mouse for menor que `idle_seconds` (padrão `120`). Defina `idle_seconds: 0` para desativar.
- **Deduplicação**: ignora notificações idênticas de `(agent, session, kind)` enviadas há menos de 15 segundos usando um arquivo de estado no diretório temporário (`ntfy-agent-hooks.state`).

## Modo Manual

Qualquer script ou agente pode chamar o hook diretamente sem stdin:

```sh
sh ~/ntfy-hook.sh claude --kind attention --text "Aguardando aprovação"
```

```powershell
powershell -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "C:\Users\YOUR_USER\ntfy-hook.ps1" claude -Kind attention -Text "Aguardando aprovação"
```

## Privacidade e Segurança

- Sempre retorna código de saída `0` e nunca escreve em stdout.
- Nunca envia texto de prompt, saída do agente, entrada/saída de ferramentas, conteúdo de arquivos, comandos ou e-mail — apenas o nome de exibição do agente, status e nome da pasta do projeto (ou `--text` no modo manual, truncado em 200 caracteres). Com `include_title` ligado, também o título da conversa.
- Timeout HTTP de 3 segundos, sem retentativas.

## Testes

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File tests/run.ps1
```

```sh
sh tests/run.sh
```
