# Hotfix: stuck-microphone-freezes-the-app

origin: session
status: partial

## Symptom
Com o microfone do Mac travado, cada toque na tecla congela o app por 10 s, e os
toques feitos nesse tempo chegam juntos e congelam de novo. Visto em 2026-12-26,
na versão `7f415fb`. O log do app depois de reaberto:

```
nevertype: failed to start recording: Error Domain=com.apple.coreaudio.avfaudio Code=1937010544 "(null)" UserInfo={failed call=err = PerformCommand(*ioNode, kAUStartIO, NULL, 0)}
nevertype: failed to start recording: Error Domain=com.apple.coreaudio.avfaudio Code=1937010544 "(null)" UserInfo={failed call=err = PerformCommand(*ioNode, kAUStartIO, NULL, 0)}
nevertype: failed to start recording: Error Domain=com.apple.coreaudio.avfaudio Code=1937010544 "(null)" UserInfo={failed call=err = PerformCommand(*ioNode, kAUStartIO, NULL, 0)}
```

O registro do macOS (`log show`) dá a hora de cada `AVAudioEngine.start()`, na
main thread, e de quando ele voltou:

| processo | começou | voltou com erro | presa por |
|---|---|---|---|
| antes de reabrir | 15:12:33,439 | 15:12:43,551 | 10,1 s |
| antes de reabrir | 15:12:43,617 | 15:12:53,715 | 10,1 s |
| antes de reabrir | 15:12:54,625 | 15:13:04,730 | 10,1 s |
| antes de reabrir | 15:13:04,815 | 15:13:14,916 | 10,1 s |
| depois de reabrir | 15:13:40,027 | 15:13:50,137 | 10,1 s |
| depois de reabrir | 15:13:50,252 | 15:14:00,347 | 10,1 s |
| depois de reabrir | 15:14:00,713 | 15:14:10,787 | 10,1 s |

São 71 s de main thread parada em 97 s. Das seis tentativas que vieram depois de
uma falha, no mesmo processo, quatro começaram de 62 a 115 ms depois dela, o que
combina com toques que esperavam na fila.
A pessoa fechou e reabriu o app no meio, e a versão reaberta congelou igual.

No serviço de áudio, a cada tentativa: `could not establish a timeline after
waiting 10000000 microseconds` e `Device BuiltInMicrophoneDevice is not running`.
O erro 1937010544 é `'stop'`, `kAudioHardwareNotRunningError`.

## Checkpoint
hypothesis: `AudioRecorder.start()` chama `engine.start()` na main thread sem
prazo. Quando o microfone não entrega áudio, o macOS espera 10 s antes de
devolver o erro, e o app inteiro espera junto: a bolinha não muda, o menu não
abre, e os toques se acumulam para repetir a espera.
falsification_test: um microfone que demora 10 s para recusar, entregue pela
costura que os testes já usam (`open(inputFormat:startMicrophone:)`), e a chamada
voltar antes disso no código de hoje.
blind_spots: por que o microfone travou é do macOS, fora deste repositório. O que
o registro mostra: o Mac acordou às 15:09:04 com outro app segurando o microfone
desde antes de dormir; às 15:12:33 nenhum app conseguia áudio, e outros programas
receberam o mesmo erro quatro vezes; e às 15:14:10,85, no primeiro instante em que
ninguém segurava o microfone, ele abriu em 34 ms. O estado travado não foi
reproduzido de propósito, porque pede pôr o Mac para dormir.

## Preservation
- Um microfone que abre dentro do prazo grava como antes, e o erro de um que
  recusa dentro do prazo chega igual, com o arquivo apagado.
- Um microfone lento e saudável não é recusado: em 96 aberturas de 25 e 26/12, a
  mediana foi 40 ms e a maior, 511 ms.
- O microfone não fica aberto entre usos, nem quando responde depois do prazo.

## Root cause
`AudioRecorder.start()` chamava `AVAudioEngine.start()` na main thread, sem prazo.
A chamada é síncrona, e com um microfone que não entrega áudio o macOS leva 10 s
para responder. Nesse tempo o app não desenha, não abre o menu e não recebe
tecla, e os toques acumulados disparam a mesma chamada de novo.

## Fix
files_changed: Sources/NeverTypeCore/MicrophoneStart.swift (novo),
Sources/NeverTypeCore/AudioRecorder.swift
`MicrophoneStart` roda o início numa fila própria e a main espera no máximo 3 s.
Passado o prazo, a gravação falha como já falhava, com a bolinha e o ícone
cortados, e o início abandonado fecha o próprio motor quando volta, sem que
ninguém espere. Enquanto ele não volta, `start()` recusa na hora, antes de tocar
no CoreAudio. O prazo é seis vezes a abertura saudável mais lenta das 96 medidas,
com folga para um fone Bluetooth, que troca de perfil ao abrir o microfone.

## DoD
- [x] Com o microfone travado, quem chama fica preso no máximo o prazo, e não 10 s
- [x] Os toques feitos enquanto ele não responde são recusados na hora, e só o
      primeiro chega ao microfone
- [x] O início abandonado é fechado uma vez, mesmo se abrir atrasado, antes de o
      próximo ser aceito
- [x] Um microfone que abre ou recusa dentro do prazo se comporta como antes

## Regression
WHEN o microfone fica 10 s sem responder e então devolve `kAudioHardwareNotRunningError`
THEN a chamada volta em cerca de 3 s com `AudioError.microphoneNotAnswering`, sem
gravação em curso e sem `recording.wav` no disco. Medido: 11,3 s antes do conserto,
3,0 s depois.
test: Tests/NeverTypeCoreTests/AudioRecorderTests.swift, `stuckMicrophoneDoesNotFreezeTheApp`
oracle_type: specified
reproduction: synthetic
verification: red-green

Os casos em volta (abre a tempo, recusa a tempo, toques repetidos, resposta
atrasada que abre ou que falha) estão em `MicrophoneStartTests.swift`.

## Deviations
- `partial` porque o microfone travado é simulado no teste: o travamento de verdade
  pede pôr o Mac para dormir com outro app gravando. O caminho saudável foi
  conferido no app instalado, em 2026-12-26: o microfone abriu em 42 ms, um ditado
  de 2,1 s virou texto em 522 ms, e o microfone foi solto no fim.
- A bolinha cortada não diz a saída, que está no outro app. O aviso que nomeia quem
  segura o microfone passaria de dois arquivos de código, então não é deste hotfix:
  entra ao lado, em `MicrophoneUsers.swift`, com `DictationCycle.swift` e `main.swift`.
- Enquanto o início abandonado não volta, ele também segura o microfone, por até 7 s.
  Não achei forma documentada de interromper `AVAudioEngine.start()` de outra thread.
