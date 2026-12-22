<p align="center">
  <img src="assets/NeverTypeIcon.svg" width="112" height="112" alt="Logo do NeverType">
</p>

<h1 align="center">NeverType</h1>

<p align="center">
  Ditado por voz local no macOS.<br>
  <sub>Áudio, modelo e transcrição ficam no seu Mac.</sub>
</p>

<p align="center"><a href="README.md">English</a></p>

<p align="center">
  <a href="https://github.com/pe-menezes/never-type/actions/workflows/ci.yml"><img src="https://github.com/pe-menezes/never-type/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
</p>

Segure o **⌘ direito**, fale em português ou em inglês e solte para colar a
transcrição no cursor. O NeverType percebe qual dos dois você falou; não há
nada para ajustar. Ele fica na barra de menus e transcreve no seu Mac usando
Whisper. A única conexão de rede que ele abre é a checagem de atualização que
você dispara pelo menu.

Ditados curtos mediram cerca de **600 ms** com o modelo carregado em um MacBook
Pro M4 Pro. A [comparação de modelos](docs/model-choice.md) detalha as medições e
o que foi avaliado.

## Recursos

- Segure para gravar ou dê dois toques para falar com as mãos livres. Mais um
  toque encerra; Esc descarta a gravação.
- Escolha pelo menu um modificador compatível, Fn ou um botão extra do mouse.
  Uma segunda tecla opcional inicia a gravação com as mãos livres com um toque.
- Um indicador flutuante mostra a atividade da gravação e o progresso da
  transcrição. Clique nele para abrir o menu, inclusive em apps em tela cheia.
- Copie transcrições recentes, adicione dicas de vocabulário e substituições de
  texto ou ative a abertura junto com o sistema.

Aguarde a transcrição terminar antes de iniciar outro ditado.

A [referência](docs/reference.md) detalha os controles, teclas aceitas e ajustes.

## Requisitos

- Mac com Apple Silicon e macOS 14 ou mais recente.
- Swift 6.0.3 ou mais recente, fornecido pelo Command Line Tools do Xcode ou Xcode.
- Nada mais para instalar antes: o instalador baixa o modelo Whisper de 547 MB,
  armazenado separadamente do app, e um `cmake` fixado para compilar quando não
  houver um.

## Instalar

O NeverType atualmente distribui o código-fonte. A instalação compila o app na
sua máquina e cria um certificado local de assinatura.

Com as Command Line Tools instaladas:

```bash
git clone https://github.com/pe-menezes/never-type.git
cd never-type
bash scripts/install.sh  # compila, baixa o modelo, instala e abre o app
```

A primeira vez leva alguns minutos. Se a sua rede bloquear o Hugging Face, o
instalador monta o modelo no Mac a partir do original da OpenAI, um download de
1,6 GB; se o CDN da OpenAI também estiver bloqueado, ou se você já tiver o
arquivo, o [guia de instalação](docs/INSTALL.pt-BR.md#se-a-rede-bloquear-o-download)
explica como trazê-lo de outro Mac.

Conceda **Microfone** e **Acessibilidade** quando o macOS pedir e dite em um campo
de texto para verificar a instalação. O [guia de instalação](docs/INSTALL.pt-BR.md)
traz o roteiro completo, solução de problemas e atualização; um agente de código
também pode segui-lo.

## Privacidade

O app instalado não faz requisição de rede por conta própria. A única exceção
é o **Check for Updates…** do menu: ao clicar, o app roda `git fetch` no clone
de origem de onde foi compilado e diz se há versão mais nova. Nada checa por
timer nem ao abrir. Aplicar a atualização abre o Terminal e roda
`scripts/update.sh` lá; o app nunca se atualiza por dentro. Os scripts de
instalação e atualização baixam código-fonte, o pacote fixado do `cmake` e o
arquivo do modelo quando você os executa: a fonte do whisper.cpp é conferida
contra um commit fixado, e o pacote do `cmake` e o modelo contra um SHA-256
fixado. A versão nova do próprio NeverType vem do repositório dele, sem essa
conferência.

O NeverType guarda as últimas 30 transcrições, o áudio do último ditado, o
áudio de cada ditado cuja transcrição falhou (guardado até o **Transcribe
Again**, no menu, transformá-lo em texto, ou até você apagar), seu vocabulário
e um log de diagnóstico em
`~/Library/Application Support/NeverType/`, sem criptografia própria do app.
O log registra tempo e tamanho da transcrição, sem o texto. **Clear History…**,
na raiz do menu, pergunta antes e então apaga as transcrições e o áudio
armazenados, e avisa se algum arquivo não pôde ser apagado.

A inserção usa a área de transferência. Por padrão, o conteúdo anterior é
restaurado após 0,6 s, desde que a área de transferência não tenha mudado nesse
intervalo. Se a colagem automática for bloqueada, a transcrição fica na área de
transferência para colagem manual. O texto ditado é marcado como oculto, mas
gerenciadores que ignoram essa marca podem guardá-lo. Copiar explicitamente um
item do histórico deixa o texto na área de transferência.

A afirmação sobre rede se baseia em inspeção manual do código; o CI não a
verifica. A [referência](docs/reference.md#the-check-behind-no-network-at-run-time)
documenta as verificações e seus limites.

## Limitações

- O NeverType transcreve português e inglês e escolhe um dos dois a cada
  ditado, pelo áudio, sem ajuste. O primeiro ditado depois de trocar de idioma
  leva perto do dobro do tempo, porque é decodificado de novo no idioma novo.
  Um ditado muito curto, com menos de 1,5 s de fala, segue o idioma do anterior
  quando o áudio não basta para saber, e por isso nunca passa o NeverType para o
  inglês. Um ditado que mistura os dois é decodificado num só, e qualquer outro idioma
  sai como português ou inglês. O inglês foi medido com vozes sintéticas do
  macOS e uma gravação humana; sotaque real não foi medido.
- Gravações mais longas levam mais tempo para transcrever: 404 s de fala mediram
  cerca de 13 s. O indicador flutuante mostra o progresso durante a transcrição.
- Com um fone Bluetooth como entrada padrão e a tampa aberta, o NeverType
  grava pelo microfone embutido do Mac sozinho, sem mudar o ajuste do sistema.
  O fone só é usado como microfone com a tampa fechada, quando o Mac não
  informa se a tampa está aberta, ou num Mac sem microfone embutido, e o modo
  de microfone Bluetooth reduz a qualidade do áudio.
- Outro código executando como seu usuário pode usar o certificado local para
  se passar pelo NeverType e herdar suas permissões. Veja a seção de
  [assinatura](docs/reference.md#signing-and-what-it-costs).

## Desenvolvimento

```bash
bash scripts/build-app.sh  # compila a dependência nativa whisper.cpp e o app
swift build && swift test # swift-testing
```

O diretório gerado `vendor/` é necessário antes de executar SwiftPM diretamente.
Os testes de integração com modelo e áudio são condicionais; uma execução verde
sem esses arquivos não exercita a transcrição.

- [Referência técnica](docs/reference.md): arquitetura, controles e armazenamento.
- [Escolha do modelo](docs/model-choice.md): medições de qualidade e latência.
- [Problemas encontrados](docs/pitfalls.md): falhas e suas correções.
- [Abertura com o sistema](docs/launch-at-login.md): medições de inicialização.
- [Áudios de avaliação](fixtures/README.md): como gravar amostras para testes locais.

## Licença

MIT. Depende do [whisper.cpp](https://github.com/ggml-org/whisper.cpp) (MIT) e do
modelo Whisper da OpenAI (MIT, código e pesos).
