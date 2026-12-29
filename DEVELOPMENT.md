# Guia de retomada do desenvolvimento

Este documento registra a arquitetura e o estado do cliente macOS SMS Nobreak para continuar o trabalho caso o histórico do chat não esteja disponível.

## Escopo do app

O app roda no Mac como cliente. Ele lê do NAS o estado do nobreak e executa no Mac a política local de alerta e desligamento. O painel HTML é um arquivo local dentro do bundle. O app consulta o serviço do NAS. O monitor USB é administrado separadamente no NAS.

Fluxo de dados:

```text
SMS USB → serviço de estado no NAS (127.0.0.1:18080)
        → túnel SSH iniciado pelo Mac (localhost:18080)
        → app macOS consulta /api/state a cada 5 s
        → painel local e política de alerta/desligamento do Mac
```

O app conecta a `root@iomega-nas.local` pela porta SSH 22 e encaminha a porta local 18080 para `127.0.0.1:18080` no NAS. O auxiliar askpass recupera a senha das Chaves do macOS. Na primeira conexão, solicita a senha e a guarda no chaveiro usando Security.framework. A opção Redefinir senha SSH remove o item. Diagnóstico SSH fica em `/tmp/SMSNobreak-ssh.log`.

## Arquivos do projeto

- `src/SMSNobreakApp.swift`: ciclo de vida, prevenção de instâncias duplicadas, status item, janela WebKit local, túnel SSH, consulta da API, notificações e desligamento local.
- `src/mac-dashboard.html`: UI local do cliente Mac. O script de build substitui `@@BUILD_VERSION@@` pela versão daquela compilação.
- `Resources/Info.plist`: metadados e descrições de privacidade. O build acrescenta as configurações próprias de cada alvo.
- `Resources/askpass.sh`: interface para solicitar ou recuperar a senha SSH nas Chaves do macOS.
- `Resources/SMSNobreak-menubar.png`: imagem do plugue para o item de status.
- `Resources/SMSNobreak.icns`, `SMSNobreak.iconset/`, `SMSNobreak-logo.png`: ícones do app.
- `build.sh`: build universal, assinatura ad hoc, validação e criação dos ZIPs.
- `dist/`: ZIPs instaláveis e `SHA256SUMS.txt`.

## Alvos e comportamento de menu

### macOS 12+

Compilado com `-D MACOS_BELOW_13`, alvo mínimo macOS 12, `arm64` e `x86_64`. Usa entrada AppKit explícita (`NSApplication` e delegate). O bundle recebe `LSUIElement=true`, inicia como app de barra e não mostra um menu próprio ao lado da maçã. O `NSStatusItem` é criado depois de aplicar `.accessory`, usa largura quadrada fixa e `isVisible=true`. Detalhes abre ao iniciar.

### macOS 13+

Alvo mínimo macOS 13, `arm64` e `x86_64`. Usa `MenuBarExtra` do SwiftUI e começa na barra; o painel abre pelo item do menu. Ambos os alvos usam `LSUIElement=true` e política de ativação `.accessory`, mantendo o app fora do Dock e do seletor Command+Tab.

Os dois alvos definem `LSMultipleInstancesProhibited=true`. Há também uma verificação de instância no delegate que ativa a instância existente e encerra a segunda. Não abrir os dois bundles ao mesmo tempo: ambos usam a porta local 18080.

## Monitoramento e política local

- Se o túnel cair, o app alerta uma vez por perda e tenta reconectar a cada 10 minutos. A recuperação cancela o estado de falha. Uma leitura USB indisponível também gera alerta.
- O monitor USB em `nas/sms_app_service.py` continua ativo após dez falhas e aguarda 10 minutos antes de tentar novamente. O serviço pode ser instalado em `/mnt/system/sms-nut-probe/sms_app_service.py` no NAS, preservando a configuração existente.
- O monitor começa ao abrir o app e consulta `/api/state` a cada 5 segundos.
- A janela pode ser fechada sem encerrar o app; use **Sair do app** para encerrá-lo.
- Limite e atraso são locais ao Mac, em `UserDefaults`: `shutdownThreshold` (padrão 80%) e `shutdownDelayMinutes` (padrão 5 minutos).
- O aviso e o temporizador só começam quando a leitura atual indica operação em bateria e atingiu o limite.
- Leitura com mais de 12 segundos é considerada vencida. Sem estado atual, o app não agenda desligamento.
- Retorno da energia, leitura vencida ou bateria acima do limite cancela a contagem.
- Notificações e o pedido de desligamento podem exigir permissões do macOS. O desligamento real não foi simulado.

## Build e validação

Requisitos: Xcode Command Line Tools com `xcrun swiftc`, `lipo`, `codesign` e `ditto`.

Na raiz `release-source/`:

```sh
zsh build.sh
shasum -a 256 -c dist/SHA256SUMS.txt
```

O build gera:

- `dist/SMSNobreak-macOS12-universal.zip`
- `dist/SMSNobreak-macOS13plus-universal.zip`

A versão do bundle e do painel usa `AAAAMMDD.HHMM`, criada uma vez por execução do build e gravada em `CFBundleVersion`.

Checagens úteis:

```sh
lipo -info "$TMPDIR/smsnobreak-release-build/SMS Nobreak macOS 12.app/Contents/MacOS/SMSNobreak"
codesign --verify --deep --strict "$TMPDIR/smsnobreak-release-build/SMS Nobreak macOS 12.app"
plutil -p "$TMPDIR/smsnobreak-release-build/SMS Nobreak macOS 12.app/Contents/Info.plist"
```

Os ZIPs usam assinatura ad hoc e não são notarizados pela Apple. Em outro Mac, o Gatekeeper pode exigir abrir pelo menu de contexto **Abrir**.

## Publicação

Repositório: <https://github.com/albertovm/SMS_Nobreak_MacOS>, branch `main`.

Antes de publicar, confirmar que README, Swift, HTML, recursos, script, ZIPs e checksums estão sincronizados. Após rebuild, recalcular `dist/SHA256SUMS.txt`, verificar ambos os arquivos, então publicar todos os arquivos alterados no mesmo commit.

## Estado conhecido e próximo teste

O usuário informou que o ícone parece estar funcionando no Mac de teste com macOS 12 depois da compilação com `LSUIElement`. O bundle testado tinha versão `20261221.1033`. Ainda é útil confirmar nesse Mac:

1. Plugue aparece à direita na barra de menus e abre o menu do SMS.
2. **Abrir Detalhes**, fechar a janela e reabri-la pelo ícone não encerra o app.
3. Uma segunda abertura não cria outra instância nem outro túnel.
4. Não simular desligamento enquanto a política de produção não estiver explicitamente pronta para esse teste.

Se o ícone sumir novamente, primeiro conferir `LSUIElement`, `LSMultipleInstancesProhibited`, a chamada a `installStatusMenu()` no ramo `MACOS_BELOW_13`, a assinatura do bundle e a compilação exibida no rodapé.
