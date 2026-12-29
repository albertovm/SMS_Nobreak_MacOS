# SMS Nobreak para macOS

App de barra de menus para monitorar no Mac o estado de um nobreak SMS conectado ao NAS. O painel e seus controles são locais; o NAS só fornece as leituras do nobreak.

## Pacotes

| Arquivo | Requisito | Menu de barra |
| --- | --- | --- |
| `dist/SMSNobreak-macOS12-universal.zip` | macOS 12.0 ou posterior | NSStatusItem do AppKit |
| `dist/SMSNobreak-macOS13plus-universal.zip` | macOS 13.0 ou posterior | MenuBarExtra do SwiftUI |

Os dois pacotes são universais e incluem `arm64` (Apple Silicon) e `x86_64` (Intel). Use apenas uma versão por vez, pois ambas encaminham a mesma porta local, `18080`.

## Instalação

1. Escolha o ZIP conforme a versão do macOS e descompacte.
2. Mova `SMS Nobreak.app` para `/Applications` ou `~/Applications`.
3. Abra o app. Ele inicia o monitor local e solicita a senha SSH do NAS na primeira conexão. A senha é guardada nas Chaves do macOS e recuperada automaticamente nas próximas conexões.
4. A versão macOS 12 abre **Detalhes** automaticamente na inicialização; a versão macOS 13+ fica inicialmente na barra de menus. Use o ícone da tomada para abrir ou ocultar **Detalhes**. O app fica na barra de menus e não aparece no Dock nem no seletor Command+Tab. Fechar a janela mantém o app e o monitor ativos; **Sair do app** encerra o monitor.

A versão macOS 12 usa uma entrada AppKit explícita (`NSApplication` + delegate) para exibir o ícone da barra e a janela. O bundle define `LSUIElement` para iniciar como app de barra sem menu de aplicativo separado; o item da barra é criado depois de aplicar o modo acessório e usa largura fixa com visibilidade explícita. O bundle bloqueia novas instâncias pelo LaunchServices; se outra instância já estiver ativa, a segunda tentativa é encerrada e traz a janela existente para frente. Cada compilação recebe um identificador `AAAAMMDD.HHMM`, exibido no rodapé de Detalhes e gravado em `CFBundleVersion`. Ambas as versões são compiladas para Intel e Apple Silicon.

Os pacotes são assinados localmente com assinatura ad hoc e não são notarizados pela Apple. Em outro Mac, o Gatekeeper pode exigir que o usuário abra o app pelo menu de contexto **Abrir** na primeira vez.

## O que o app faz

- Inicia o monitoramento do Mac ao abrir o app.
- Cria um túnel SSH local `18080 → iomega-nas.local:127.0.0.1:18080`.
- Consulta `http://127.0.0.1:18080/api/state` e mostra comunicação, alimentação, carga, tensão de entrada e saída e frequência.
- Usa limite e atraso configurados localmente no Mac. Os padrões são **80%** e **5 minutos**; podem ser alterados na página de detalhes.
- Selecione em Detalhes, abaixo de Leituras do nobreak, o nobreak de referência. A escolha é salva no Mac. Quando o nobreak selecionado está em bateria e a carga fica abaixo do limite, envia um alerta e inicia a contagem local para desligar o Mac. Se a energia voltar, a leitura ficar desatualizada ou a bateria subir acima do limite, cancela a contagem.
- Detecta perda de comunicação SSH, HTTP ou USB e emite uma notificação. O monitor permanece ativo e tenta recuperar a conexão automaticamente a cada 10 minutos quando o túnel cai. A API é consultada a cada 5 segundos enquanto o túnel funciona.
- A senha SSH fica nas Chaves do macOS, vinculada ao serviço `com.alberto.smsnobreak.ssh` e à conta `root@iomega-nas.local`. O app não grava a senha em arquivos. Use **Redefinir senha SSH…** no menu para removê-la e informar uma nova.
- O app consulta o serviço do NAS. O monitor USB em `nas/sms_app_service.py` tenta novamente após 10 minutos quando esgota as tentativas locais. Sua instalação é administrada no NAS.

O app considera a leitura SMS vencida após 12 segundos e a leitura APC após 75 segundos, considerando a coleta a cada 30 segundos. Sem referência selecionada ou se ela estiver indisponível, o desligamento não é iniciado. A identificação usa série USB quando disponível, ou porta e identificadores USB na ausência de série. Sem comunicação atual, não inicia a contagem de desligamento. Os valores ficam em `UserDefaults` neste Mac (`shutdownThreshold`, `shutdownDelayMinutes` e `upsReferenceKey`); não são sincronizados nem incluídos no pacote.

O macOS pode pedir autorização para mostrar notificações e para que o app use Eventos do Sistema ao solicitar o desligamento. O desligamento real não foi simulado durante os testes de compilação.

## Painel Global Nobreak no NAS

O painel identifica os nobreaks USB e oferece um botão por modelo. Os perfis atuais são SMS Manager III Senoidal e APC Back-UPS ES 600. Cada perfil tem leituras e histórico próprios. O APC é consultado pelo serviço apcupsd existente, em modo somente leitura.

O painel oferece gráficos, histórico de 30 dias, eventos e saúde da comunicação. A interface atualiza a cada 30 segundos. Consulte [nas/README.md](nas/README.md) para os arquivos e a API do servidor.

## Retomar o desenvolvimento

Veja [`DEVELOPMENT.md`](DEVELOPMENT.md) para arquitetura, estado atual, validação e passos de recuperação do desenvolvimento.

## Arquivos

- `src/SMSNobreakApp.swift`: ciclo de vida, menu de barra, túnel SSH, leituras e lógica de alerta/desligamento local.
- `src/mac-dashboard.html`: janela local incluída no bundle; não é servida pelo NAS.
- `Resources/askpass.sh`: diálogo nativo para a senha SSH, sem armazenamento de credenciais.
- `Resources/Info.plist`: identificador e textos de privacidade do app; o script de build define o mínimo de macOS por pacote.
- `Resources/SMSNobreak.icns`, `SMSNobreak-menubar.png`, `SMSNobreak-logo.png` e `SMSNobreak.iconset/`: ícones do app e da barra de menus.
- `src/SMSKeychain.swift`: acesso às Chaves do macOS pelo auxiliar de autenticação.
- `nas/sms_app_service.py`: monitor USB e recuperação no NAS.
- `build.sh`: recompila as duas versões universais, monta os bundles, assina localmente e cria os ZIPs.
- `dist/`: pacotes universais prontos para instalar.

## Dependências e NAS

Requer Xcode Command Line Tools (`xcrun swiftc`, `lipo`, `codesign`, `ditto`) para compilar. O Mac deve alcançar `iomega-nas.local` por SSH na porta 22; o serviço de estado no NAS deve responder em `127.0.0.1:18080`.

O host SSH (`root@iomega-nas.local`), a porta e o endpoint estão definidos em `SMSNobreakApp.swift`. Para outro NAS, altere esses valores e o destino de encaminhamento antes de compilar.

## Compilar

```sh
./build.sh
```

O script compila quatro executáveis (Intel e Apple Silicon para cada alvo), monta dois `.app` universais, verifica as assinaturas e grava os ZIPs em `dist/`.

### Informações adicionais no painel do NAS

O perfil APC mostra sensibilidade, limites de transferência, tensões nominais, fabricação, série, alarme, autoteste, tempos em bateria e limites de desligamento informados pelo apcupsd. O perfil SMS mostra bypass, boost, bateria baixa e flags USB. Consulte [a documentação do servidor](nas/README.md) para os campos e limitações.
