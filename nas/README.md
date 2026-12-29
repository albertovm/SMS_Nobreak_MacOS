# Painel SMS no NAS

Os arquivos desta pasta são instalados em `/mnt/system/sms-nut-probe/`. O servidor existente inicia por `start-services.sh` e o monitor USB continua usando `sms_monitor.py`. O app macOS pode continuar consultando `/api/state` sem alterações.

- `sms_page_server.py` serve a interface e a API nas portas 18080 da LAN e de loopback.
- `sms_dashboard.html` é o painel local, com atualização a cada 30 segundos, gráficos, eventos, configuração e controles.
- `sms_history.py` mantém `history.sqlite3` no volume persistente. A coleta ocorre a cada 30 segundos e a retenção é de 30 dias. A API limita os gráficos a aproximadamente 600 pontos por período.
- `sms_app_service.py` registra transições de comunicação e alimentação no log de serviço. A coleta importa esses eventos e o monitor aguarda 10 minutos após atingir o limite de falhas.

## API

`GET /api/state` mantém o contrato de estado existente. `GET /api/history?hours=24` aceita 1, 12, 24, 168 ou 720 horas e retorna pontos agregados, eventos, última leitura válida e estatísticas. A disponibilidade representa a proporção de amostras registradas válidas. O tempo em bateria é aproximado pela contagem de amostras válidas de 30 segundos. Lacunas não representam estado conhecido.

O campo bruto de potência é exibido sem conversão. Watts, percentual de carga elétrica e autonomia exigem validação do protocolo e da curva de descarga. A temperatura é a informada pelo equipamento.

A interface conserva os controles de desligamento. Preserve `config.json` na atualização. O painel permite operações de controle na rede local conforme as restrições de IP existentes. Não exponha a porta à internet.

## Investigação de potência e corrente

O arquivo local do PowerView `resource/protocolos/monofasico.xml` identifica `PotenciaSaida` no quadro de estado e aplica divisão por 10. As amostras observadas nesta unidade retornam zero nesse campo. A unidade e a validade da medição precisam ser confirmadas para este equipamento. A página oficial do [SMS PowerView Mobile](https://sms.com.br/produtos/detalhe/acessorios/gerenciamento/sms-powerview-mobile/) descreve potência de saída em percentual para os equipamentos compatíveis.

O quadro monofásico consultado não contém corrente de saída medida. O campo `CorrenteBateria` aparece no protocolo trifásico e representa corrente da bateria. O gráfico de corrente permanece sem dados até existir uma fonte validada de corrente de saída. A tensão isolada não permite calcular amperagem. Com potência aparente medida em VA, a corrente RMS pode ser estimada por VA/V; com watts, também é necessário o fator de potência.
