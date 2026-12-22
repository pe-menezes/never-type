---
tags: [shell, idempotency, build-scripts, cli, developer-experience]
modules: [scripts/]
applies_to: [commands, configs]
confidence: inferred
---
# Pattern: Contrato dos scripts de shell

<!-- vibeflow:auto:start -->
## What

Os scripts de shell em `scripts/` seguem o mesmo esqueleto: mesmo modo estrito,
mesma resolução de raiz, mesmas quatro funções de saída, idempotência e
verificação antes de destruir. Um script novo que não siga isso destoa na hora.

## Where

São onze scripts de shell. Oito são executáveis e seguem o esqueleto sem
exceção: `scripts/setup-bench.sh`, `bench.sh`, `record-fixture.sh`,
`build-app.sh`, `fetch-model.sh`, `install.sh`, `verify-install.sh` e
`update.sh`. Os outros três são bibliotecas carregadas por `source`:
`model-artifacts.sh`, em `setup-bench.sh` e, desde 22/12/2026, em
`fetch-model.sh`, só quando o Hugging Face não atende e depois de conferir
`vendor/` (as cópias de teste que levam só o `fetch-model.sh` seguem
funcionando), com o pino do `openai/whisper` que os dois leem;
`pinned-cmake.sh`, em
`build-app.sh` (desde 22/12/2026, porque `build-app.sh` mexe no keychain antes
de chegar no `cmake` e não roda inteiro em teste; a biblioteca devolve o
resultado em `CMAKE_BIN` e o motivo da falha em `CMAKE_ERROR`, e quem a carrega
escreve a mensagem e limpa a pasta que passou); e `app-location.sh`, em
`install.sh`, `verify-install.sh` e `update.sh` (desde 22/12/2026: diz onde o
app mora, em `APP_PATH`, `APP_FOLDER`, `APP_INSTALLED` e `APP_OTHER_COPY`, e
devolve 1 com `APP_ERROR` quando o app instalado não pode ser trocado por este
usuário; decidir não toca o disco, e quem cria `~/Applications` é o
`install.sh`). Elas só definem funções que devolvem código de saída, e o modo
estrito e as funções de saída são de quem as carrega. Os
oito em Python (`count-swift-warnings.py`, `convert-checkpoint.py`,
`test-count-swift-warnings.py`, `test-convert-checkpoint.py`,
`test-model-artifacts.py`, `test-install-scripts.py`, `test-install-audit.py` e
`test-blocked-network-audit.py`) ficam fora deste padrão.
O `convert-checkpoint.py` roda no `/usr/bin/python3` 3.9 das Command Line
Tools, chamado por esse caminho e com `-I` no `fetch-model.sh` e no
`setup-bench.sh` (o `python3` do PATH e o `PYTHONPATH` não entram), só com a
biblioteca padrão: nenhum script do projeto instala pacote de
Python, e toda suposição sobre o arquivo é erro com mensagem, nunca `assert`,
que o `python3 -O` apaga.

Desde 22/12/2026 os scripts da instalação rodam sob `/bin/bash` 3.2 e o PATH do
sistema (`/usr/bin:/bin:/usr/sbin:/sbin`), que é o que um Mac só com as Command
Line Tools tem, e é assim que `test-install-scripts.py` e o `install.yml` os
rodam. No 3.2, array vazio com `set -u` aborta em `"${a[@]}"`.

## The Pattern

*Os trechos citados nesta seção são fotografia de antes da tradução de
29/08/2026 (o `fail` com `erro:`, "sem permissão de escrita em /Applications…",
"o NeverType não encerrou…"); hoje os scripts imprimem `error:`, "no write
permission in /Applications…" e "NeverType did not quit…". O esqueleto é o mesmo.*

```bash
#!/bin/bash
# <uma frase do que faz>
#
# <por que faz assim, quando não for óbvio — inclusive o que já deu errado>
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

info() { printf '\033[1;34m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[1;32m  ok\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m  !\033[0m  %s\n' "$*"; }
fail() { printf '\033[1;31merro:\033[0m %s\n' "$*" >&2; exit 1; }
```

`REPO_ROOT` vem de `BASH_SOURCE`, nunca do diretório de trabalho: um script
copiado para `/tmp` resolveria caminhos a partir de `/` e procuraria em
`//models`.

**Pré-requisito caro é conferido antes do trabalho caro.** Descobrir no fim é o
jeito mais certo de a pessoa desistir:

```bash
# scripts/install.sh
# Conferido agora, e não depois de compilar por minutos: num Mac gerido ou com
# usuário não-admin, /Applications não é gravável, e descobrir isso no fim é o
# jeito mais certo de a pessoa desistir.
[ -w /Applications ] || fail "sem permissão de escrita em /Applications. ..."
```

*Fotografia de antes de 22/12/2026. Hoje a mesma conferência é
`locate_app || fail "$APP_ERROR"`, de `app-location.sh`, no começo do
`install.sh` e antes do `git fetch` do `update.sh`: sem app instalado e sem
escrita em `/Applications`, segue em `~/Applications`; com o app instalado e
sem escrita nele ou na pasta dele, para e diz o que dá para fazer. A regra é a
mesma, o caro vem depois.*

**O lugar do app vem de uma resposta só.** Os três scripts leem
`app-location.sh`; nenhum escreve `/Applications` por conta própria. O app
instalado é trocado onde está, ou não é trocado, e nunca muda de pasta (a
Acessibilidade é do app naquele lugar), e a segunda cópia é avisada, nunca
apagada. Teste da troca de `/Applications` em cópia usa a regex de
`test-install-scripts.py`, que não pega `$HOME/Applications` nem
`~/Applications`.

**Esperar por evento, não por relógio:**

```bash
# scripts/install.sh
pkill -x NeverType || true
for _ in $(seq 1 30); do
  pgrep -x NeverType >/dev/null || break
  sleep 0.2
done
pgrep -x NeverType >/dev/null && fail "o NeverType não encerrou. ..."
```

## Rules

- `set -euo pipefail` sempre. Sob `pipefail`, `grep` que pode não casar vai entre
  `{ grep ... || true; }` — senão derruba o script antes do fallback.
- Todo script roda duas vezes seguidas sem quebrar e sem refazer trabalho pronto.
- Pré-requisito que pode faltar é conferido no começo, com a instrução de
  correção na mensagem.
- Espera por condição observável, com limite e falha explícita. Nunca `sleep` fixo.
- Artefato baixado é conferido (checksum ou commit) antes de ser usado; se não
  conferir, é removido, e se não sai, o script para dizendo qual apagar.
- Diretório de build é recriado do zero: reaproveitar meio-configurado faz o
  cmake falhar de forma obscura.
- Nada de `osascript` para controlar app: exige autorização de Automação do TCC
  e trava o script num diálogo modal na primeira execução de qualquer máquina.

## Examples from this codebase

File: `scripts/setup-bench.sh` — validação com magic e tamanho, com o piso por
modelo (vem da tabela `MODELS`, proporcional ao artefato real), e remoção do que
não confere:
```bash
is_valid_ggml() {  # <arquivo> <piso em MB>
  [ -f "$1" ] || return 1
  [ "$(head -c 4 "$1" | xxd -p)" = "$GGML_MAGIC_HEX" ] || return 1
  [ "$(( $(stat -f%z "$1") / 1048576 ))" -ge "$2" ]
}
```

File: `scripts/build-app.sh` — trava de keychain devolvida em qualquer saída:
```bash
trap 'security lock-keychain "$KEYCHAIN" 2>/dev/null || true' EXIT
```
<!-- vibeflow:auto:end -->

## Anti-patterns

- **`trap ... RETURN` sozinho para limpar temporário.** Não dispara quando o
  script sai por `fail`, e uma chave RSA sem senha ficava esquecida em `$TMPDIR`.
  Some `EXIT`.
- **`>/dev/null 2>&1` em comando que pode falhar.** O usuário via "configuração
  do cmake falhou" sem nenhuma causa. Grave em log e cite-o no `fail`.
- **`find ... ! -name 'algo.a'` para escolher artefatos.** Exclusão por nome é
  frágil: qualquer arquivo novo do upstream entra em silêncio. Liste o que quer.
- **`rm -rf` do que a pessoa tem antes do `cp` do novo.** O `install.sh`
  encerrava o app, apagava o instalado e só então copiava: com o disco cheio
  ou a pasta sem escrita, sobrava nada, ou um `NeverType.app` vazio. A troca
  prepara o novo ao lado, dentro da mesma pasta, e confere antes de parar ou
  apagar qualquer coisa; depois renomeia, e o `trap` de `EXIT` devolve o
  anterior ao lugar em toda saída antes do fim. Renomear dentro da mesma pasta
  pede escrita na pasta e, no macOS 15, no próprio app: o `locate_app` para
  antes com um app em que este usuário não escreve. Pastas de dentro que ele
  não apaga não impedem a renomeação, e o anterior fica como sobra, com aviso
  do caminho.
