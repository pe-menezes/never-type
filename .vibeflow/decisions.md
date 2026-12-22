# Decisões

Registro das decisões de arquitetura, a mais recente primeiro. O backlog guarda
a lista curta em "Decidido e fechado"; aqui fica o contexto de cada uma.

### 2026-12-22: O app transcreve português e inglês, e quem decide o idioma é o áudio
**Decision:** O `Transcriber` guarda o idioma do último ditado, começando em
português, e decodifica com ele. Depois pergunta ao modelo qual dos dois
idiomas estava no áudio: um passo só do decoder a partir do token de início
(`whisper_decode` com `whisper_token_sot`), sem novo encode, e a comparação
dos logits dos tokens de idioma de `pt` e `en` (`DictationLanguage.heard`).
Se for o outro, guarda o novo e decodifica de novo, uma vez, sem perguntar
outra vez. Ditado de uma janela pergunta depois de ler o texto, e só se veio
texto; ditado de mais janelas pergunta no `encoder_begin_callback` da segunda,
quando o encoder ainda tem a primeira, e a troca devolve `false`, que corta a
passada ali e joga fora o texto parcial. Empate, valor que não é número ou
passo que falha deixam o idioma como está. O aquecimento não pergunta, e o
menu não muda.
**Context:** Com o idioma fixo em `pt`, 6 de 24 falas nativas em inglês saíram
traduzidas para português; em `en`, 0 erro em 324 palavras (vinte e três vozes
do macOS e uma gravação humana, que saiu inteira em português). A pergunta
custa de 2 a 25 ms com a máquina carregada. Em dez ditados reais em português,
de 5 a 46 s, a chance dada ao inglês ficou entre 0,0003 e 0,0013 e nenhum
trocou; no de 46 s o texto saiu idêntico com e sem a pergunta no meio. Em
inglês nativo a chance ficou acima de 0,99, e em português curto ("Sim.")
abaixo de 0,03 (tudo medido em 22/12 com o modelo e os parâmetros do app).
O preço: o primeiro ditado depois de trocar leva perto do dobro, um ditado que
mistura as línguas sai num idioma só, e outro idioma sai como um dos dois.
**Discarded alternatives:** Opção de idioma no menu (português decodificado em
`en` errou 53 de 56 palavras, então quem esquece de voltar estraga todo ditado
seguinte). Seguir o idioma do Mac (é o mesmo erro sem a pessoa ver o ajuste:
um Mac em inglês decodificaria o português em `en`, os mesmos 53 de 56).
`language = "auto"` do whisper.cpp (roda o encoder duas vezes sobre a primeira
janela, perto de 500 ms a mais em todo ditado, contra 2 a 25 ms da pergunta).
**Revisão do mesmo dia (conserto 1 da auditoria):** a comparação simples dos
logits trocava para o inglês com palavra curta em português ("Não." saía
"No."). A regra virou: vantagem é o logit do inglês menos o do português;
abaixo de 2, português com qualquer duração; de 2 ou mais com 1,5 s de fala ou
mais, inglês; de 2 ou mais com menos de 1,5 s, fica o idioma atual; passo que
falha ou vantagem que não é número também deixa o atual. Os segundos de fala
são a soma das regiões que o VAD manteve; na segunda janela contam 30 s. A
regra é assimétrica de propósito: português decodificado em inglês erra 53 de
56 palavras, e inglês decodificado em português acerta a maior parte, então na
dúvida o português é o lado seguro, e a volta a ele não espera duração. Em 329
falas ela deixou em português 189 de 189 falas em português e, com 1,5 s ou
mais, trocou certo em 42 de 42 para o inglês e em 48 de 48 na volta. 72 de 118
palavras curtas em português, em cinco vozes do macOS, pendiam para o inglês,
com vantagem de até 5,49 e nunca mais de 1,12 s de fala. O idioma novo passou
a ser gravado só depois de a segunda passada voltar.

### 2026-12-22: Na rede que bloqueia o Hugging Face, o próprio Mac monta o modelo do original da OpenAI
**Decision:** `fetch-model.sh` ganhou um quarto passo, depois do instalado, de
`models/` e do Hugging Face: o original da OpenAI (`large-v3-turbo.pt`,
1.617.941.637 bytes, sha256 `aff26ae4…`, que é também o caminho no CDN),
convertido no Mac por `scripts/convert-checkpoint.py`, só com a biblioteca
padrão do `/usr/bin/python3` das Command Line Tools e a `libggml-base.a` de
`vendor/` ligada numa `.dylib` na hora (`xcrun clang++ -dynamiclib -Xlinker
-force_load`, que não corta o caminho na vírgula como o `-Wl,`). O conversor
roda por `/usr/bin/python3 -I`, então o `python3` do PATH e o `PYTHONPATH` não
entram. O resultado só vale com o sha256 fixado do modelo, o mesmo
do arquivo do Hugging Face, e passa pela mesma troca de nome das outras
origens. O passo entra quando o Hugging Face não atende (sem conexão, erro
HTTP, certificado) ou manda outra coisa, com uma linha que diz o motivo, o que
vai fazer e que baixa 1,6 GB; não entra quando o modelo começou a descer e a
conexão caiu, porque aí a rede não bloqueia. Tudo que falha barato vem antes do
download grande: a `libggml-base.a` conferida pela linha dela no `MANIFEST`,
o espaço em disco e os dois arquivos de apoio do `openai/whisper` no commit
fixado, agora num lugar só (`model-artifacts.sh`). O original de
`~/.cache/whisper/` é usado se confere, e nunca apagado; o baixado vai para
`.cache/`, sai depois que o modelo está no lugar e fica para a próxima
tentativa se algo falha depois dele. A bancada usa o mesmo conversor com a
`libggml-base.dylib` do Homebrew, e saíram dela o venv, os pacotes de Python, a
exportação do certificado do sistema, o download do conversor oficial e o
`whisper-quantize`. A única saída manual que resta é trazer o `.bin` de outro
Mac para `models/`. O `install.yml` ganhou um terceiro cenário, no macos-26,
com o `huggingface.co` apontado para 127.0.0.1 no `/etc/hosts`, e os dois
cenários antigos ficam vermelhos se o modelo saiu do original.
**Context:** Rede de empresa costuma bloquear o Hugging Face, e até aqui a
instalação parava ali e mandava instalar Homebrew e Python e converter três
modelos, ou trazer o arquivo de outro Mac. O conversor oficial do whisper.cpp
lê o `.pt` pelo `torch`, porque 232 dos 587 tensores do turbo estão guardados
por coluna. Lido o formato direto do zip e do pickle, e quantizado pela própria
ggml por `ctypes`, saem os bytes de hoje nos três modelos com a biblioteca de
`vendor/` e no turbo também com a do Homebrew (ggml 0.9.11), em 3,1 s de CPU,
25 s de relógio com o disco frio e 631 MB de memória (medido em 22/12). O
pickle é aberto só com os nomes que o original usa (`collections.OrderedDict`,
`torch._utils._rebuild_tensor_v2`, `torch.HalfStorage`): um `.pt` qualquer
executaria o que nomeasse.
**Discarded alternatives:** Publicar o modelo numa release do GitHub (um
arquivo a manter para sempre, e um lugar a mais para confiar). `torch` e
`numpy` fixados por hash (80 MB de pacotes presos à versão do Python da Apple).
Compilar o `whisper-quantize` (pede a fonte, o `cmake` e 1,6 GB de arquivo
intermediário em f16). Seguir para o original também quando a conexão cai no meio (1,6 GB
para cobrir uma queda que uma segunda rodada resolve).

### 2026-12-22: O app mora em `/Applications` ou em `~/Applications`, e quem decide é uma biblioteca só
**Decision:** `scripts/app-location.sh` (só funções) é a única resposta para
"onde o NeverType mora", lida por `install.sh`, `verify-install.sh` e
`update.sh`. A tabela: app instalado (o de `/Applications`, quando há um em
cada pasta) se troca onde está, com ou sem escrita em `/Applications` para um
app de `~/Applications`, e com duas cópias o aviso diz onde está a outra; app
instalado em que este usuário não escreve, ou cuja pasta ele não escreve, para,
nas duas pastas; sem app e com escrita, instala em `/Applications`; sem app e
sem escrita, instala em `~/Applications`, criada se faltar, com uma linha
dizendo que ali não precisa de administrador. Parar é antes de compilar no
`install.sh` e antes do `git fetch` e do `git pull` no `update.sh`, com o app
que roda intacto, o motivo, o dono (`stat -f%Su`) e as saídas escritas: usar a
versão que está lá, que só pede o modelo (`fetch-model.sh`); atualizar pela
conta dona, quando não é este usuário; ou quem administra o Mac apaga o app, e
então o próprio `install.sh` instala um novo. Parar também com o app sem
escrita foi decidido em 22/12, depois de a `CI` mostrar que no macOS 15 a
renomeação de um app em que este usuário não escreve falha com
`Permission denied`, dentro de uma pasta gravável (no macOS 26 funciona): para
nos dois sistemas, porque cada conta assina o app com o certificado dela e
trocar o app de outra derrubaria a Acessibilidade de quem instalou. O
`verify-install.sh` confere o app onde ele está (`/Applications` primeiro),
avisa com duas cópias e diz qual conferiu, e sem app nenhum cita os dois
lugares e o comando. O app nunca muda de pasta sozinho e nenhum script apaga a
segunda cópia. A troca nunca deixa a pessoa sem app: o `install.sh` copia o
novo para uma pasta escondida ao lado do instalado e confere a assinatura ali
antes de encerrar o que roda, e troca por duas renomeações dentro da pasta do
app, que valem para um app em que este usuário escreve, mesmo com pastas de
dentro que ele não apaga (o anterior fica então como sobra, com aviso do
caminho); o anterior volta ao
lugar se o novo não entra ou se a rodada é cortada, e só se apaga com o novo
no lugar. O `install.yml` passou a provar os dois caminhos que nenhuma
máquina tinha rodado: no macos-26, `/Applications` sem escrita
(`sudo chmod g-w`), instalação em `~/Applications` e segunda rodada no mesmo
lugar; no macos-15, um clone do primeiro pai instala em `/Applications` e o
`update.sh` desse clone traz o commit testado.
**Context:** Num Mac sem administrador, como o de empresa, a pessoa não escreve
em `/Applications` (`root:admin`, modo 775). O `install.sh` recusava e mandava
copiar o app à mão para `~/Applications`, e dali nem o verificador nem a
atualização achavam o app; o `LoginItem.isInstalledLocation` já aceitava os
dois lugares. O app assinado abre de `~/Applications`, a assinatura confere ali
e o modelo carrega no Metal com `/Applications` sem escrita, no macos-15 e no
macos-26 (medido em 22/12 na rodada 51034243231). A Acessibilidade é do app
naquele caminho: mudar de pasta obriga a pessoa a dar a permissão de novo. O
`update.sh` que roda numa atualização é o antigo (o `git pull` troca o arquivo
no meio) e chama os scripts novos sem argumento, por isso o `install.sh` decide
sozinho, sem depender de quem o chamou.
**Discarded alternatives:** Sempre `~/Applications` (moveria o app de todo
mundo que já instalou em `/Applications` e derrubaria a Acessibilidade dessas
pessoas). Perguntar à pessoa onde instalar (ela não tem como saber qual pasta
guarda a permissão, um agente instalando não teria o que responder, e a tabela
decide pelo que dá para medir: onde o app está e se a pasta aceita escrita).
Mover o app para
`/Applications` quando a escrita aparece (mesma queda da Acessibilidade, num
momento que a pessoa não escolheu). Apagar a cópia extra (pode ser a que a
pessoa usa e já tem a permissão; o script diz onde está e a decisão é dela).

### 2026-12-22: Instalar é um comando, e o Mac só precisa das Command Line Tools
**Decision:** `bash scripts/install.sh` compila, busca o modelo, encerra o app
que roda, troca o instalado e abre, nessa ordem. O modelo desce pronto:
`fetch-model.sh` fixa o endereço por revisão do repositório do ggml no Hugging
Face (`5359861c…`) e o conteúdo por sha256 (`39422170…`, 574.041.195 bytes), e
aceita, nesta ordem, o modelo instalado com esse sha256, a cópia de `models/`
com esse sha256 (sem recibo: o `.sha256` deixa de ser lido e escrito ali, e o
velho sai quando o modelo é trocado) ou o download, que vai para um temporário
na pasta de destino e só é renomeado depois de conferido. Em toda falha o
temporário some, o modelo instalado fica e a mensagem diz se não baixou (com o
motivo do curl) ou se veio outra coisa (com o tamanho), e termina nas duas
saídas: trazer o `.bin` de outro Mac para `models/` ou construir do original
com `setup-bench.sh`. O `install.sh` confere o modelo instalado como o app
confere (magic em hexadecimal e piso de 400 MB) e não compara sha256: uma
atualização nunca mexe num modelo que o app aceita. Se o modelo não vem, ele
para antes do `pkill` e antes de tocar em `/Applications`. O `cmake` é o do
PATH; sem ele, e só quando o whisper.cpp precisa compilar, `build-app.sh` usa o
pacote oficial da Kitware 4.5.2, fixado por sha256 em `scripts/pinned-cmake.sh`
(biblioteca só de funções, testável sem o keychain). O pacote fica em `.cache/`,
conferido a cada uso; o extraído vive numa pasta temporária que o `trap` de EXIT
apaga junto com o trancamento do keychain. O `install.yml` passou a provar um
Mac com as Command Line Tools e mais nada: todo passo que roda script do projeto
vê só `/usr/bin:/bin:/usr/sbin:/sbin`, e um passo falha se `brew`, `cmake`,
`whisper-cli` ou `whisper-quantize` responderem ali.
**Context:** Até aqui, instalar pedia Homebrew, `cmake`, `whisper.cpp` e Python,
3,6 GB de três modelos baixados e convertidos, para o app usar um modelo só. A
conversão do original da OpenAI dá os mesmos bytes do arquivo publicado: quatro
vezes em quatro, com torch 2.8.0, 2.13.0 e 2.16.0, Python 3.9.6, 3.14 e 3.15.3 e
`whisper-quantize` 1.8.4, 1.9.6 e o do commit fixado (medido em 22/12, num Mac e
na rodada 51034243231). Os outros dois modelos da bancada saem com bytes
diferentes dos publicados e seguem com recibo. Com o PATH do sistema e o `cmake`
fixado, `build-app.sh` compilou em 118 s no macos-15 e 132 s no macos-26, e o
modelo desceu em 12 s e 9 s. O que a prova semanal deixa de vigiar: o Homebrew,
que agora só serve à bancada. A quebra de setembro (rename da fórmula, 12/09 a
21/09) não alcança mais quem instala, e uma quebra parecida na bancada só
aparece quando alguém rodar o `setup-bench.sh`. Ficam fora da rodada também a
rede bloqueada, o `update.sh` e o macOS 14. Os testes
(`scripts/test-install-scripts.py`) rodam cópias dos scripts com endereço,
sha256 e `/Applications` trocados, contra um servidor em `127.0.0.1` com
redirecionamento, 403, página HTML com 200 e corpo cortado, sob `/bin/bash` 3.2
e o PATH do sistema.
**Discarded alternatives:** Converter em todo Mac (o caminho de antes: Homebrew,
Python e 3,6 GB para chegar aos mesmos bytes que se baixam prontos). `cmake`
pelo pip (troca a dependência do Homebrew pela do Python e do PyPI, para um
programa que a Kitware publica pronto num pacote só). Retomar download pela
metade com `curl -C -` (um temporário de uma rodada anterior não tem dono nem origem
conhecida; recomeçar custa 9 a 12 s nos runners e o sha256 confere o todo de
qualquer jeito). Comparar sha256 na atualização (trocaria, com download de 547
MB, o modelo que alguém construiu com `setup-bench.sh` ou trouxe de outro lugar
e que o app aceita; e cada atualização passaria a precisar de rede para o
modelo).

### 2026-12-22: "Transcribe Again" devolve `pending/` ao modelo, e o ditado vem primeiro
**Decision:** Uma linha no menu, "Transcribe Again (N)", acima de "Copy Last
Transcription", quando há áudio em `pending/`. O clique manda a fila ao modelo,
do mais velho ao mais novo pela data da última escrita
(`KeptAudio.pendingOldestFirst`), um arquivo por vez, com o vocabulário do
ditado. O que vira texto recebe as trocas e entra no topo do histórico, sem colar
e sem área de transferência; só depois o áudio vira `last.wav`
(`KeptAudio.promote`, um `rename(2)`). Vazio também vira `last.wav`; o que falha
de novo, e o arquivo que não abre, não é WAV ou não está em 16 bits, 16 kHz e
mono, fica, com linha no log, e a fila segue. A leitura roda fora da main
(`KeptAudio.samples(of:)`, assíncrona e sem ator). A repetição tem sessão
própria no `DictationCycle` (`retrySession`, lida por `transcribingAgain`), e
`isTranscribing` continua a falar só do ditado. A bolinha, o ícone e a falha
que fica têm um dono por vez (`retryOwnsDisplay`): a fila começa como um ditado
começa, apagando a falha que fica e os avisos curtos; o ditado que começa a
gravar, ou cujo gravador falha ao abrir, toma os três, e dali em diante o
progresso e o fim da fila não mexem em nada. O arquivo em curso termina, e o
resto espera outro clique. O áudio apagado no meio não volta como texto: a
conferência é no disco, logo antes do histórico, e a fila para. Acertos antes
da auditoria: cada arquivo depois do primeiro entra de novo em "transcrevendo",
com a borda no zero (`TranscriptionProgress` não volta entre dois zeros, e do
segundo arquivo em diante ela ficava cheia). Um clique faz no máximo
`TranscriptHistory.limit` (30) textos, contados pelos que entraram e não pelos
arquivos tentados; o resto espera outro clique, com o motivo no resumo, e não é
falha. O áudio só sai de `pending/` se o histórico com o texto chegou ao disco
(`TranscriptHistory.lastSaveReachedDisk`, que `addToHistory` devolve); senão o
texto fica no menu, o áudio fica, uma linha no log diz, e a fila segue sem
falha na bolinha. Texto só de espaço conta como vazio na fila. Uma gravação
cancelada (atalho com a tecla modificadora, ou Esc) não é ditado: com a fila
ainda correndo, a bolinha volta para ela. Clicar também tira da tela a falha
que fica, como o ditado que começa a gravar.
**Context:** Fecha o "até virar texto" da decisão de 2026-12-21. O contexto do
whisper faz uma transcrição por vez e `Transcriber` não tem como abortar, então
o texto do ditado novo espera o arquivo em curso. Com uma sessão só para os
dois, a soltura de um ditado durante a fila caía no `guard` de
`transcriptionSession.begin()` e a fala sumia sem linha (auditoria da parte 2).
**Discarded alternatives:** Repetir sozinho na abertura (um áudio que derruba o
app o derrubaria a cada abertura, e apagar ou repetir é da pessoa). Abortar a
repetição quando um ditado começa (`Transcriber` não aborta no meio, e criar
isso mexe no núcleo do whisper por um ganho de segundos). Bloquear a tecla
durante a fila (a pessoa perderia a fala de agora para recuperar a de antes; o
ditado vem primeiro). Teto de tentativas ou prazo (o áudio some em silêncio).
Converter áudio de outro formato (não é trabalho do app; o arquivo fica e a
linha diz o formato). Contar o limite de 30 por arquivo tentado (30 áudios que
falham sempre na frente nunca deixariam a fila chegar nos outros).

### 2026-12-21: O áudio que não virou texto fica guardado, e "Clear History…" sobe para a raiz
**Decision:** O nome do arquivo diz o estado do áudio, numa regra só do Core
(`KeptAudio`): `recording.wav` gravando e transcrevendo; `last.wav` quando virou
texto ou voltou vazio, no lugar do anterior, só depois de o texto estar no
histórico e entregue; `pending/<AAAAMMDD-HHMMSS>.wav` quando a transcrição
falhou ou o app morreu no meio (levado na abertura seguinte, depois da trava e
do log, com o cabeçalho consertado por `WAVHeader.repair`). O carimbo é a data da
última escrita, pelo mesmo `UnreadableFile.stamp`; nome ocupado ganha sufixo, e
nada em `pending/` é sobrescrito. Arquivo sem amostra sai, troca de nome que
falha vira linha no log. No gravador a memória vem antes do disco: o arquivo é a
cópia de segurança, e a falta dele nunca impede nem encurta um ditado
(`RecordingSink`, `RecordingEnd`). "Clear History…" sai do submenu, aparece na
raiz sempre que há algo guardado, pergunta antes com as contagens, poupa o
`recording.wav` de um ditado em curso e avisa, com os nomes, o que não conseguiu
apagar. Apaga só o que a pergunta mostrou (conserto de 2026-12-22, auditoria 3,
D1): se a lista mudou atrás do aviso, comparada inteira e não pela contagem, o
"Delete" traz a pergunta de volta dizendo que o histórico mudou
(`MenuLayout.confirmClear`).
**Context:** Decidido pela pessoa que usa o app: em 2026-12-21, "a bolinha
mostra que falhou, e o áudio fica no Mac até virar texto"; em 2026-08-29, que
"Clear History" apaga o que ela falou. Até aqui o ditado que falhava sumia, e o
começo do ditado seguinte esvaziava o `last.wav` do anterior. A opção de apagar
só aparecia com duas transcrições ou mais, então um áudio guardado sozinho não
tinha saída. Repetir a transcrição pelo menu é a parte 3b.
**Discarded alternatives:** Teto de arquivos ou prazo em `pending/` (apagar é da
pessoa, e um teto apagaria em silêncio justamente o áudio que ela quer de
volta). Repetir sozinho na abertura (um áudio que derruba o app o derrubaria a
cada abertura). Guardar também o que voltou vazio em `pending/` (vazio não é
falha da transcrição; vira `last.wav` como o que deu certo, e a falha de dois
segundos já avisa quando passa de um segundo).

### 2026-12-21: Sem modelo, a tecla avisa em vez de gravar
**Decision:** Com as duas permissões certas e o modelo em `.notLoaded`, a tecla
não grava (`DictationAttempt.showModelWarning`): ícone cortado, linha
"model not loaded: recording did not start" no log e, depois de devolver `false`
ao monitor, um aviso com um botão só, atrás do mesmo `permissionAlertGate` dos
avisos de permissão. O texto (`DictationAttempt.modelWarningText`) diz que a
gravação não começou, traz o motivo que o carregamento devolveu (`modelStatus`,
que nomeia o script quando há um) e manda sair do NeverType e abrir de novo
depois de resolver. A bolinha não muda, como na recusa por permissão, e uma
falha à mostra continua à mostra. `.loading` e `.noMetal` gravam como antes.
**Context:** Aprovado pela pessoa que usa o app em 2026-12-21, na lista de
comportamentos do app. O modelo só carrega na
abertura (`TranscriptionService.transcribe` falha sem tentar de novo), então
gravar sem ele gastava o ditado inteiro e só falhava depois de a pessoa falar.
**Discarded alternatives:** Aviso na frente da permissão que falta (a saída
dele é reabrir o app, que não resolve permissão nenhuma; a permissão tem saída
com o app aberto). Recusar também em `.loading` (o modelo pode estar pronto na
soltura, e a abertura leva segundos). Tentar carregar de novo na tecla (o
carregamento é de centenas de MB e trava a transcrição; fica para outra
decisão, se for o caso).

### 2026-12-21: Mexer no menu guarda a fala, e a bolinha mostra a falha
**Decision:** Trocar a tecla, trocar a segunda tecla com o gesto dela em curso,
abrir o painel de captura ou ligar e desligar o mãos-livres no meio de uma
gravação encerra como uma soltura (`DictationCycle.keepOrphanRecording`): som de
fim, gravador parado, mídia, transcrição com as amostras e o prompt. O texto
pronto recebe as trocas e vai só para o histórico, sem colar e sem área de
transferência; o log diz o motivo ao encerrar e, no fim, que o texto ficou no
histórico. Esc e tecla comum seguem descartando, e a linha do log passa a dizer
qual das duas (travado, só Esc cancela). A bolinha ganha o estado
`OverlayState.failed` ("Needs attention"), que aparece mesmo com "Always Show
Pill" desligado: fica até o próximo ditado gravar quando a transcrição falhou, o
gravador não abriu ou não devolveu a gravação; dura 2 s quando o texto não entrou
ou voltou vazio com 1 s ou mais de áudio (contado em amostras) ou depois de um
erro do gravador. Enquanto a bolinha mostra a falha, a regra do ícone
(`StatusIcon.redraw`, com `failing:` lido de `DictationCycle.showsFailure`) mantém
o corte em qualquer redesenho, e o fim de uma espera de 2 s só devolve ao repouso
o aviso que a criou.
**Context:** Decidido pela pessoa que usa o app em 2026-12-21. O menu é aberto
no meio de um ditado justamente por quem travou sem querer e procura a saída, e
essa pessoa já tinha falado: o descarte apagava a fala sem outro caminho até ela
(backlog D6, `estado-do-usuario.md`). Com a barra de menu escondida em tela
cheia, o ícone cortado não chega a ninguém, e a falha de transcrição sumia em
silêncio; três redesenhos (uma espera de 2 s antiga, o fim da carga do modelo e
a vigia de permissões) ainda apagavam o corte de uma transcrição que falhou
(auditoria da parte 1 de never-type-nucleo). Mudança feita sobre o ciclo que a
parte 1 levou para `NeverTypeCore`, sob teste de comportamento.
**Discarded alternatives:** Colar o texto interrompido (o menu tirou o foco de
onde a pessoa falava, e o ⌘V cairia onde o menu deixou o foco). Som de falha
(o som marca gesto, e um quinto som no ditado que já toca início, fim, trava e
descarte não diz o que falhou). Bolinha cortada também na recusa por permissão
(essa já tem o ícone e o aviso na tela, e a bolinha diria a mesma coisa com
menos palavras).

### 2026-11-05: Instalar do zero roda toda semana e em PR só dos scripts de instalação
**Decision:** O workflow `.github/workflows/install.yml` instala o NeverType do
zero num runner macOS, na ordem do `docs/INSTALL.md`, sem cache nenhum:
`PIP_NO_CACHE_DIR` no job e `HOMEBREW_CACHE` numa pasta vazia antes do primeiro
`brew`. Os passos copiam o `docs/INSTALL.md` à mão, e `docs/` fora de `paths` é
escolha, então mudança lá se repete aqui. Roda por agendamento semanal (quinta,
09:17 UTC), por `workflow_dispatch` e em PR que toca o próprio workflow ou
`build-app.sh`, `fetch-model.sh`, `install.sh`, `model-artifacts.sh`,
`setup-bench.sh` e `verify-install.sh`. A matriz tem `macos-15` com o Python 3.9.6
das Command Line Tools (o Mac limpo) e `macos-26` com o `python3` que a
imagem traz do Homebrew, 3.15.x com torch 2.15.0, e um passo exige que o
`sys.base_prefix` venha da origem que a matriz promete. O ponto mais fundo que ele
prova é a linha inteira `nevertype: model: Metal · load <n> ms · warm-up <n> ms` no
log do app, com o processo vivo. Essa linha é o que o app reporta: prova que o ggml
registrou um device Metal e que o modelo carregou e aqueceu, e não prova qual
backend o contexto usou, porque `usesMetal` enumera devices
(`Transcriber.swift:193-198`). Com o whisper fixado (`306c88f`) e a biblioteca Metal
recusada, o processo aborta com exit 134 sem linha `model:`, então hoje esse caminho
fica vermelho. Isso é comportamento desse commit, e trocar o commit reabre a
pergunta. Permissões do TCC, ditado de verdade e qualquer outra ferramenta que a
imagem já traz, como o `openssl` de `build-app.sh:123`, ficam fora, escritos no topo
do arquivo e no resumo de cada rodada.
**Context:** A instalação ficou quebrada de 12/09 a 21/09/2026, 9 dias: o rename
entrou no homebrew-core em 12/09 (`dfc545ca32`, committer `2026-09-12T16:21:44Z`; o
22/08 é a data de autoria), o PR #15 abriu em 17/09 no Rio e
mesclou em 21/09 no Rio (`2026-09-22T00:02Z`). A contribuidora achou em 5 dias, e o ganho do
agendamento é não depender de alguém instalar. O rename da fórmula no Homebrew não
gerou commit aqui, então só um gatilho de calendário vê esse tipo de quebra. Medido
nas sondas de 05/11: 6 a 9 min por job e 6,9 GB baixados por rodada (dois jobs, 3,4
GB cada de checkpoints do CDN da OpenAI). O tempo saiu pequeno, e o motivo de ficar
fora de todo PR é o download. PR de Swift fica com o `ci.yml`, que compila e testa e
nunca abre o app, então um defeito de Swift na abertura ou na carga do modelo só
aparece aqui na próxima rodada semanal que acontecer, porque a doc do GitHub avisa
que agendamento pode atrasar ou se perder. Trocar só a linha do `brew install` não
acusa nada: `brew install whisper-cpp` sai com exit 0 e instala `whisper.cpp 1.9.5`,
porque `whisper-cpp` é `oldname` da fórmula, e o que quebrou em setembro foi o
caminho em `share/`. O runner traz `HOMEBREW_NO_AUTO_UPDATE=1` com o tap de 8 a 10
dias, e o job roda `brew update` num passo próprio para ver a fórmula de hoje; falha
dele deixa o job vermelho, de propósito. Falha de rede (CDN, `brew`, `pip`, API do
GitHub) também deixa vermelho sem quebra da instalação, e uma rodada vermelha se
relê antes de virar diagnóstico. Falha de `schedule` chega por e-mail a quem criou o
workflow ou mudou o cron por último, e workflow reabilitado passa a avisar quem
reabilitou. Esse e-mail depende de a conta ter o aviso de Actions ligado, o que a
API não expõe; chegou em 05/11/2026 na rodada sabotada deste workflow, por PR. Em repositório público o GitHub desliga o
agendamento depois de 60 dias sem atividade. O segundo job falha quando a `main`
passa de 45 dias sem commit, e isso é heurística: o GitHub não define "activity", e
a idade do último commit na `main` é a leitura conservadora. Que rodada agendada não
conta como atividade é inferência, não frase da doc. Um commit antigo empurrado hoje
ou um agendamento reabilitado à mão sem commit deixam a guarda vermelha até o
próximo commit. Com rodada semanal são dois avisos antes dos 60, ou um se uma rodada
se perder, e qualquer commit na `main` zera a contagem da guarda.
**Discarded alternatives:** Rodar em todo PR (6,9 GB por PR; o ganho é ver no
próprio PR de Swift a quebra de abertura ou de carga do modelo, que fica para a
próxima rodada semanal). Só em PR (não veria rename, a causa da quebra que motivou o
workflow). Rodada em todo push na `main` (6,9 GB por commit). Rodada diária (48 GB
por semana no CDN de outra empresa para encurtar o intervalo de uma semana para um
dia). Manter o agendamento vivo com `gh api -X PUT .../enable`
pelo token do job (o aviso de falha passaria a ir para quem reabilitou). Commit
vazio automático (o `Check for Updates…` do app mostraria atualização a quem
instalou).

### 2026-10-03: Pausar a música começa ligado só em instalação nova
**Decision:** O item `Pause Media While Dictating` (PR #17, vcamaral) começa
ligado numa instalação nova e desligado numa que rodou antes de o item existir.
O app decide uma vez, no primeiro launch de um build que tem o item, e guarda o
valor em `UserDefaults` sob `pauseMedia` nos dois casos. A prova de launch
anterior é o `nevertype.log` já existir quando o app abre: todo launch desde
2026-08-29 cria o arquivo (`startLog`, que responde se havia um antes de
truncar), e nada no app ou nos scripts o apaga. A regra vive em
`MediaPause.firstValue(stored:ranBefore:)`. Ligado, uma gravação que começa com
um app tocando manda pause pelo MediaRemote, framework privado carregado por
`dlopen`, o primeiro do app, e manda play quando a gravação termina e o app que
tocava silenciou. Quem toca é lido no CoreAudio
(`kAudioProcessPropertyIsRunningOutput`), só entre apps regulares.
**Context:** O PR veio ligado para todo mundo. Na mesma revisão o padrão foi
para desligado para todo mundo, por três razões: já apareceu gente dizendo que a
música não parar é qualidade; mexer em outro app é efeito colateral; e o
alcance é parcial, porque navegador toca por um helper que o
`NSRunningApplication` não conhece (medido em 2026-10-02 com Chrome 154 no
macOS 26.6.2; Arc e Safari inferidos, não medidos). O que fechou a decisão foi
o medo de quebrar quem já usa: quem dita hoje está acostumado com a música
seguindo, e um update que passa a pausá-la muda um hábito que ninguém pediu
para mudar. Quem instala agora não tem hábito. O MediaRemote funciona sem
entitlement no 26.6.2 e no 27.0, 7 de 7 entre as duas máquinas, e não abre
socket (`lsof -i` e `-U` vazios com comando em voo). A Apple fechou a consulta
"está tocando?" no 15.4 e pode fechar o comando; o código trata símbolo ausente
e loga o pause que não chegou.
**Discarded alternatives:** Ligado para todo mundo (a versão do PR: muda o
hábito de quem já usa). Desligado para todo mundo (a primeira correção desta
revisão: quem instala agora só acha o item se for procurar no submenu).
Reconhecer quem já usa pelas chaves em `UserDefaults` (só existem depois que a
pessoa muda algum ajuste; neste Mac são quatro, todas de mudanças). Reconhecer
pela pasta em Application Support (o `install.sh` cria a pasta com o modelo
antes do primeiro launch). O `install.sh` gravar o padrão (divide a regra entre
shell e Swift, e deixa de fora quem roda o build direto). Sem o filtro de app
regular (um som de notificação terminando passaria por "o pause chegou", e o
play ligaria um player que ninguém tinha ligado). O toggle de play/pause do
teclado no lugar do pause explícito (mandado no silêncio, liga a música).
Resolver o app responsável pelo helper do navegador (a cadeia de ppid chega ao
app no Chromium; o XPC do WebKit é filho do launchd e fica fora dela). Fica
para um PR próprio, se alguém pedir.

### 2026-09-18: Rede só no clique; aplicar é coisa do Terminal
**Decision:** O app ganha o item de menu `Check for Updates…`, que roda `git
fetch` no checkout de origem (caminho carimbado em `NeverTypeRepoRoot` no
`Info.plist`) só quando a pessoa clica, e responde com um alerta: atualizado,
versão nova, ou não deu para checar. Nada automático: sem timer, sem checagem
no launch, sem preferência. `Update Now` abre o Terminal rodando
`scripts/update.sh`; o app nunca aplica de dentro. A regra vive em
`Sources/NeverTypeCore/UpdateCheck.swift` (spec
`.vibeflow/specs/check-for-updates-part-1.md`). A regra geral, que o Don't de
`conventions.md` passa a carregar como exceção: o app nunca abre socket por
conta própria; rede é coisa de script, e script roda no Terminal.
**Context:** PR #14 (vcamaral, 2026-09-16) propôs checagem diária e no launch,
ligada por padrão, com o `update.sh` disparado pelo próprio app. A conversa com
o autor fechou em duas coisas: a promessa "sem rede" protege o conteúdo ditado,
e um fetch num repositório público não carrega nada disso; a checagem
automática era a única parte que vazava algo de verdade (IP e horário de uso,
todo dia), e ninguém a pediu. Quem instalou pelo Claude e não usa git queria
saber se há versão nova e aplicar sem lembrar de comando; o clique dá isso.
**Discarded alternatives:** Checagem diária ligada por padrão (PR #14): vaza
uso, rouba foco com modal, e é o "phone home" que quem escolheu o app por
privacidade não quer. Aplicar dentro do app, com janela de progresso e pid por
variável de ambiente (PR #14): `install.sh` mata o app no meio do script e
qualquer falha depois disso fica sem janela, o padrão número um de
`docs/pitfalls.md`. Handoff total para o Terminal, sem checagem no app: mantém
"zero socket" à letra, mas perde o aviso de versão nova, que era o pedido.

### 2026-09-04: Devolver o foco é ativar o app anterior
**Decision:** Ao fechar uma janela do app, a ativação vai para o app que estava
na frente quando ela abriu (`NSRunningApplication.activate(from: .current,
options: [])`, a ativação cooperativa do macOS 14), lembrado antes de o app se
ativar. `NSApp.hide(nil)` fica só como fallback: nada lembrado, o próprio app
lembrado, ou ativação recusada. Vive em `FocusHandback` (NeverTypeCore), com as
chamadas de sistema por parâmetro.
**Context:** `hide` esconde todas as janelas do app, o orb junto. Visto em
2026-09-03 no painel de captura, que tinha copiado a linha da janela do
vocabulário: a tecla era escolhida, o painel fechava, e o orb sumia até a
gravação seguinte. A janela do vocabulário fazia o mesmo desde que existe;
hotfix em 2026-09-04.
**Discarded alternatives:** `NSApp.hide` sozinho (esconde o orb).
`NSApp.deactivate()` (a documentação diz para não chamar, e não diz quem fica
ativo depois). `canHide = false` no painel do orb (resolve o sintoma e mantém o
mecanismo que esconde o resto).

### 2026-09-01: O gatilho é escolhido apertando, dentro do modo escuta
**Decision:** O gatilho pode ser qualquer modificador dos dois lados, Fn ou um
botão do mouse a partir do terceiro, escolhido num painel que espera a próxima
tecla. Tecla comum, combinação, ⇧, ⌘ esquerdo, Caps Lock e os dois cliques
principais são recusados com o motivo na tela. Um segundo gatilho, opcional e da
mesma tabela, trava o mãos-livres com um toque. O app continua escutando sem
interceptar: nenhum `CGEventTap`.
**Context:** PRD `.vibeflow/prds/gatilho-por-captura.md`, discovery de
2026-09-01: quem testou pediu a própria tecla, o gesto de apertar para escolher
(Wispr Flow) e um botão do mouse. O modo escuta é o que dispensa interceptar, e
interceptar é o que pode congelar a entrada do sistema inteiro. Um início em
falso custa microfone, tom e pill, por isso as teclas de atalho do dia a dia são
recusadas.
**Discarded alternatives:** `CGEventTap` interceptando (I1: callback lento
congela o teclado). Dependência `KeyboardShortcuts` (SPM contra a linkagem
estática e o hardened runtime). Vários gatilhos ao mesmo tempo (o "+" do Wispr
Flow). Combinação com tecla comum para mãos-livres, o "⌥ Space" (chega ao app da
frente, insere espaço inflexível, e é o atalho padrão de Raycast e Alfred).

### 2026-09-01: Mãos-livres pode ser desligado
**Decision:** O duplo toque que trava a gravação tem um interruptor no menu,
ligado por padrão, guardado em `UserDefaults` sob `handsFree`. Desligado, um
toque curto conclui na própria soltura, sem a espera de 300 ms pelo segundo
toque, e (desde 2026-09-04) a segunda tecla de mãos-livres também não faz nada.
**Context:** Quem trava sem querer precisa de uma saída do modo, e o modo custa
a todo mundo até 300 ms num toque abaixo do limiar de 250 ms. A razão estava só
em `HotkeyMonitor.swift` (`handsFreeEnabled`) e no PR #5, que some depois do
merge; o backlog (H16) pediu o registro aqui, porque o interruptor cria uma
preferência permanente para todo mundo que já usa o app.
**Discarded alternatives:** Armar a janela do segundo toque como sempre e
recusar a trava quando ele chegasse (mantém um timer para um gesto que não pode
acontecer e deixa um estado que nenhuma entrada produz). Não oferecer saída
(quem trava sem querer fica sem como sair, salvo Esc a cada vez).
