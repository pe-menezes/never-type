English: [INSTALL.md](INSTALL.md)

# Instalar o NeverType

Este guia pode ser seguido diretamente ou por um agente de código. As etapas
marcadas com **PARE E PEÇA** exigem interação da pessoa que instala.

O NeverType é compilado na máquina de quem instala e usa um certificado local
para manter a identidade do app entre atualizações. Ainda não há binário
pré-compilado para distribuição. O que a máquina precisa ter são as Command Line
Tools da Apple: um comando compila o app, baixa o modelo, instala e abre.
Homebrew, Python e um `cmake` próprio não são necessários.

## Antes de começar

Consulte [pitfalls.md](pitfalls.md) para detalhes dos problemas de instalação
e compilação já encontrados.

**Quatro coisas neste roteiro exigem a pessoa, e nenhum agente as resolve:**
instalar as Command Line Tools, conceder Microfone, conceder Acessibilidade e
ditar a frase que prova a instalação. Elas estão marcadas com **PARE E PEÇA**
abaixo, com o texto a dizer.

## O que você pode consertar sozinho, e o que não pode

| Pode | Pare e pergunte |
|---|---|
| Disparar `xcode-select --install` e esperar | Qualquer coisa com `security list-keychains` |
| Recompilar depois de falha de build | Apagar `~/Library/Keychains/nevertype-signing.keychain-db` |
| Repetir um download interrompido | Escrever fora do repositório e de `~/Library/Application Support/NeverType/` |
| Rodar `bash scripts/fetch-model.sh` para modelo ausente ou inválido | Trocar um app quando este usuário não escreve nele ou na pasta dele |
| | Mudar o app entre `/Applications` e `~/Applications`, ou apagar uma cópia |
| | Desativar verificação para fazer um passo passar |

A linha do keychain não é excesso de zelo. `security list-keychains -s`
**substitui a lista inteira**: errar ali tira o keychain de login da pessoa, e
as senhas de Wi-Fi, Safari e apps podem ficar indisponíveis até restaurar a lista. O `build-app.sh` tem um guarda-corpo
exatamente por isso. Não improvise nesse comando.

E apagar o keychain de assinatura **revoga a permissão de Acessibilidade**: a
pessoa vai ter que conceder tudo de novo.

## 1. Pré-requisitos

```bash
uname -s   # precisa ser Darwin
uname -m   # precisa ser arm64
sw_vers -productVersion   # precisa ser 14 ou maior
```

Intel ou macOS antigo: **pare**. Sem Metal a transcrição fica ~11× mais lenta, e
o projeto recusa de propósito.

### Command Line Tools: PARE E PEÇA

```bash
xcode-select -p   # se falhar, não estão instaladas
```

Faltando, rode `xcode-select --install` e diga à pessoa:

> Abriu uma janela do macOS pedindo para instalar as Ferramentas de Linha de
> Comando. Clique em **Instalar** e aceite os termos. São alguns minutos. Me
> avise quando terminar.

Elas trazem a toolchain do Swift 6 e o SDK do macOS que o build usa. Xcode
completo **não** é necessário. Confirme com `xcode-select -p` antes de
seguir. Não aceite "já instalei" sem conferir.

Uma instalação de um tempo atrás responde `xcode-select -p` carregando um Swift
mais velho do que o build precisa, e o que o build imprime então não nomeia nada
útil. Confira também a versão:

```bash
swift --version   # 6.0.3 ou mais novo
```

Abaixo de 6.0.3 elas precisam ser atualizadas, e isso é **PARE E PEÇA**. O build
recusa antes, dizendo a versão que achou e de qual toolchain ela veio.

## 2. Clonar

```bash
git clone https://github.com/pe-menezes/never-type.git nevertype && cd nevertype
```

## 3. Instalar com um comando

```bash
bash scripts/install.sh
```

Nesta ordem, ele confere o Mac e decide onde o app fica, compila, busca o
modelo, copia o app novo ao lado do instalado e verifica a assinatura ali,
encerra o NeverType que estiver rodando, põe o novo no lugar e o abre. A troca
é feita com duas renomeações na pasta do app, e o anterior só é apagado com o
novo no lugar: se algo falha ou a rodada é cortada, a pessoa fica com o app que
tinha.
**Leva alguns minutos na primeira vez**. É normal, não interrompa. Rodado de
novo, não refaz trabalho pronto.

- **Compilar.** O `build-app.sh` clona o whisper.cpp num commit fixo, confere,
  compila estático e assina o app. Usa o `cmake` do `PATH`, se houver. Sem ele,
  baixa o pacote oficial do `cmake` da Kitware (89 MB), fixado por SHA-256,
  guarda em `.cache/` e extrai só para aquele build.
- **O modelo.** Veja abaixo. Tudo o que pode falhar na rede acontece antes de
  mexer no app instalado.

Ele recusa sistemas incompatíveis.

### Onde o app fica

Em `/Applications/NeverType.app` quando este usuário escreve em
`/Applications`, e em `~/Applications/NeverType.app` quando não escreve, como
num Mac de empresa sem administrador: o `install.sh` cria `~/Applications` se
faltar e diz em uma linha que ali não precisa de administrador. O
`verify-install.sh` e o `update.sh` acham o app nos dois lugares.

App já instalado é trocado **onde está**, e nunca muda de pasta: o macOS prende
a Acessibilidade ao app naquele lugar, e mudar obriga a dar a permissão de novo.
App que este usuário não consegue trocar para tudo antes de compilar, nas duas
pastas, e é **PARE E PERGUNTE**:

- **Este usuário não escreve na pasta do app**, como `/Applications` num Mac
  sem administrador.
- **Este usuário não escreve no próprio app**, como num app que outra conta do
  Mac instalou, ou num que um `sudo bash scripts/install.sh` deixou. Cada conta
  assina o app com o certificado dela, então trocar o app tiraria a
  Acessibilidade da conta a que ele pertence; no macOS 15 a renomeação também
  falha.

Nada é tocado, e a mensagem diz qual dos dois é, de quem é o app quando ele é
de outra conta, e as saídas: usar a versão que está lá, porque este usuário só
precisa do modelo e `bash scripts/fetch-model.sh` o busca; atualizar pela conta
a que ele pertence; ou quem administra o Mac o apaga, e então
`bash scripts/install.sh` instala um novo e o macOS pode pedir a Acessibilidade
de novo. Qual delas é decisão da pessoa. Com uma segunda cópia em
`~/Applications`, a mensagem diz onde ela está.

Com uma cópia em cada pasta e `/Applications` aceitando escrita, os scripts
atualizam a de `/Applications` e dizem onde está a outra. Nenhum script a apaga.

### O modelo

São 547 MB e ele **não vem no app**. O `install.sh` o busca com o
`scripts/fetch-model.sh`, que usa, nesta ordem: o modelo já instalado, uma cópia
em `models/`, um download do Hugging Face ou, quando o Hugging Face não atende,
uma montagem no próprio Mac a partir do original da OpenAI. Cada um precisa ter
o SHA-256 fixado no script, e o download ou a montagem vai para um arquivo
temporário que só substitui alguma coisa depois de conferido.

Modelo já instalado que o app aceita (magic do ggml e pelo menos 400 MB) fica
como está: o `install.sh` não baixa de novo nem compara checksum, então uma
atualização nunca mexe nele.

Se o modelo não vem, o `install.sh` para **antes** de encerrar o app que está
rodando e antes de trocar o instalado, e diz que nada foi trocado. A mensagem
do `fetch-model.sh` logo acima diz o que houve, com o motivo do curl ou o
tamanho do que veio, e termina no que fazer em seguida.

### Se a rede bloquear o download

Acontece em rede corporativa, e o Hugging Face costuma estar na lista de
bloqueio. O sintoma pode ser erro de conexão, erro HTTP, certificado em que o
Mac não confia, ou uma **página HTML de erro salva com nome de modelo**, sem
erro nenhum junto; essa página o `fetch-model.sh` recusa pelo checksum.

**O instalador resolve sozinho.** Em qualquer desses casos o `fetch-model.sh`
diz em uma linha por que o Hugging Face não entregou o modelo e o monta no Mac a
partir do original da OpenAI, cujo CDN raramente é bloqueado. Isso baixa
**1,6 GB** (o checkpoint original) em vez de 547 MB, mais 7 MB do repositório
`openai/whisper` num commit fixado, buscado por causa de dois arquivos pequenos
dele, e a conversão leva cerca de meio minuto. Não precisa de nada além das
Command Line Tools: a conversão é o `scripts/convert-checkpoint.py`, com o
Python que vem com elas e a biblioteca ggml que o `install.sh` acabou de
compilar. O resultado precisa ter o mesmo SHA-256 fixado do arquivo que o
Hugging Face publica, e tem. O original é apagado depois que o modelo está no
lugar; um que já esteja em `~/.cache/whisper/` e confira é usado e fica onde
está.

Se o download **começou** e a conexão caiu, a rede não bloqueia o Hugging Face,
e o script para sem baixar o 1,6 GB: rode o instalador de novo. Se cair de novo
do mesmo jeito, como faz um proxy com limite de tamanho por arquivo, traga o
`.bin` de outro Mac, como abaixo.

**A única saída manual**, quando o CDN da OpenAI também está bloqueado: trazer
o modelo de outro Mac. Copie só o `.bin` para `models/` no repositório, nunca
direto no destino, e rode o instalador de novo:

```bash
mkdir -p models
cp /caminho/do/ggml-large-v3-turbo-q5_0.bin models/
bash scripts/install.sh
```

O `fetch-model.sh` só o instala se o SHA-256 for o fixado; arquivo com outros
bytes fica onde está, e o script segue para o download.

O download do `cmake` pode falhar sozinho: ele é uma release do GitHub, e o
download de uma release vai para outro endereço do GitHub, diferente daquele de
onde você clonou este repositório. A mensagem diz então para rodar de novo o
mesmo comando ou pôr um `cmake` seu no `PATH`. A fonte do whisper.cpp vem do
`github.com`, como este repositório, então uma rede que deixou você cloná-lo
deixa passar também.

## 4. Conceder permissões

Se você abriu o app antes de instalar ou substituir o modelo, encerre-o pelo
menu e abra novamente. O modelo é carregado apenas na inicialização. Executar
`install.sh` também encerra a instância anterior e abre a nova.

O app pede duas permissões ao abrir, uma de cada vez: primeiro o microfone, e a
Acessibilidade só depois que o pedido do microfone for respondido. **As duas
exigem sua interação.**

### Microfone: PARE E PEÇA

> O macOS vai perguntar se o NeverType pode usar o microfone. Clique em
> **Permitir**. Sem isso não há áudio.

Se o pedido não aparecer em uns 10 segundos, rode
`bash scripts/verify-install.sh` e siga o que ele diz sobre o microfone:

- **nunca respondido** (`never answered`): peça à pessoa que feche o NeverType
  pelo menu da barra e abra de novo. Ele pede o microfone na abertura. Não mande
  a pessoa aos Ajustes: até o pedido ser respondido, o NeverType pode não estar
  na lista do Microfone, e essa página não tem **+** para adicioná-lo.
- **negado** (`denied`): peça à pessoa que abra **Ajustes do Sistema ›
  Privacidade e Segurança › Microfone** e **ligue o NeverType** na lista.

Não passe para a Acessibilidade sem que a pessoa confirme que o microfone está
permitido. Se ele ainda faltar depois, segurar a tecla pede de novo enquanto o
macOS não tiver resposta, e um aviso diz que o app está esperando quando já há
um pedido aberto, quando o pedido volta ainda sem resposta ou quando a resposta
não vem em 10 segundos. Depois de uma recusa, o aviso oferece abrir a página do
Microfone. A linha "Microphone:
missing" no menu vem com **Ask for Microphone Access…** embaixo enquanto o
microfone nunca foi respondido, e com **Open Microphone Settings…** depois de
uma recusa.

### Acessibilidade: PARE E PEÇA

Esta é a mais fácil de não notar, e é o modo de falha mais provável de uma
instalação nova. Sem ela o app não consegue inserir texto. Se a pessoa tentar
ditar mesmo assim, a gravação é bloqueada antes de capturar áudio, e um aviso
oferece abrir a página certa dos Ajustes. O ícone cortado, a linha
"Accessibility: missing" no menu e o `nevertype.log` repetem o diagnóstico, e o
corte some sozinho cerca de um segundo depois de ligar a Acessibilidade.

> Abra **Ajustes do Sistema › Privacidade e Segurança › Acessibilidade** e
> **ligue o NeverType** na lista. Se ele não estiver lá, clique no **+** e escolha
> o NeverType na pasta **Aplicativos**. Se ele também não estiver lá, ele está
> na pasta Aplicativos dentro da sua pasta pessoal: nessa janela, aperte
> **⌘⇧H** e abra **Aplicativos**.
>
> Isso é o que deixa o app enviar o comando de colar no cursor. Sem isso, tentar
> ditar abre um aviso em vez de gravar um áudio que não poderá ser inserido.
>
> Depois de ligar, tente a tecla outra vez. Se o macOS ainda disser que a
> permissão está ausente, **encerre o NeverType pelo menu da bandeja e abra de
> novo**.

O instalador imprime o caminho que usou, em "Installing into …"; quando a
pessoa procurar o app pelo **+**, diga esse a ela.

Não continue sem que a pessoa confirme que fez.

## 5. Verificar

```bash
bash scripts/verify-install.sh
```

Confere app instalado, assinatura, processo vivo e modelo válido por bytes. Sai
com código diferente de zero e lista tudo que está errado de uma vez. Modelo
ausente, que não é ggml ou cortado tem um conserto só, `bash scripts/fetch-model.sh`,
que troca o arquivo ruim sozinho.

Também lê a última linha `permissions:` que o app escreveu no `nevertype.log` e
diz qual permissão falta e onde ligá-la. Essa parte é aviso, e nunca muda o
código de saída. É o que o app leu por último, então a prova continua sendo o
ditado inserir texto.

### O teste que fecha a instalação: PARE E PEÇA

> Abra um campo de texto qualquer: uma mensagem, um documento, a busca do
> Spotlight não.
>
> Segure o **⌘ da direita**, fale uma frase, e solte.
>
> O texto tem que aparecer onde o cursor está.

Se o texto aparecer, a instalação está concluída. Caso contrário, confira as
permissões no menu e o diagnóstico Model (segure Option ao abrir o menu).
Depois de instalar um modelo ausente, encerre e reabra o app antes de tentar
novamente.

## 6. Atualizar

Quando a pessoa disser *"atualiza pra mim"*, é um comando só:

```bash
cd nevertype && bash scripts/update.sh
```

Ele confere se há versão nova comparando três coisas: o commit **instalado**
(carimbado no bundle), o commit **local** e o **remoto**. E se já estiver tudo
igual não faz nada. Havendo diferença: traz, compila, instala e roda a
verificação. Modelo que o app aceita fica como está, então a atualização não
baixa modelo.

Ele lê o commit instalado no app onde ele está, em `/Applications` ou
`~/Applications`, e a reinstalação troca o app nesse mesmo lugar.

**Ele para em sete casos. Em três deles você também para:**

- **Alterações locais não commitadas.** Ele lista e recusa. **Não rode
  `git reset --hard` nem `git stash` por conta própria**. Commitar, guardar ou
  descartar é decisão da pessoa, e descartar apaga trabalho dela.
- **Pull que não é fast-forward.** A branch local divergiu da remota. Resolver
  isso sozinho pode perder commits dela. Pergunte.
- **App que este usuário não consegue trocar.** Ele para antes do `fetch`, do
  pull e de compilar, com as saídas de "Onde o app fica" acima. Pergunte.

Nos outros quatro a mensagem diz o que fazer: o diretório não é um clone git
(clone e rode `build-app.sh` e `install.sh`); o clone não tem remoto; o `fetch`
falhou (rede); a branch não acompanha nenhuma remota (ele dá o comando).

As permissões sobrevivem à atualização, porque o certificado de assinatura é
estável entre compilações da mesma máquina. É por isso que
`~/Library/Keychains/nevertype-signing.keychain-db` **nunca deve ser apagado**:
apagá-lo revoga a Acessibilidade e a pessoa precisa conceder tudo de novo.

Depois de atualizar, o teste continua sendo o mesmo: **ditar uma frase.**

A versão instalada também aparece no menu da bandeja, em "Version:", com o Option
segurado na hora de abrir o menu.

**Instalou antes de 22/12/2026?** Aquela instalação deixou perto de 5 GB que o
app não usa: `models/` (1,2 GB) e `.cache/venv` (700 MB) no clone, e
`~/.cache/whisper` (3,4 GB). O app carrega só o que está em
`~/Library/Application Support/NeverType/models`. Podem sair, menos para quem
usa a bancada (`models/` e `~/.cache/whisper`) ou o pacote `whisper` da OpenAI,
dono daquela última pasta. Apagar é decisão da pessoa: pergunte.

## Como usar

- Segure **⌘ direito**, fale, solte. O texto aparece onde o cursor está.
- **Dois toques rápidos** travam em mãos-livres; um toque encerra; **Esc** descarta.
- Qualquer tecla comum, ou Esc, durante o hold cancela e descarta o áudio.
- A pílula flutuante mostra o nível do microfone enquanto grava; se as barras não
  mexem, não está entrando som.
- O menu da bandeja tem histórico, escolha da tecla e vocabulário. "Clear
  History" apaga o texto guardado e o áudio do último ditado.
