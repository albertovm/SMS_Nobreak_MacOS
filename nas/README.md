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

## Global Nobreak

O painel descobre os dispositivos USB e apresenta um botão para cada perfil identificado. O nome do host aparece ao lado de Global Nobreak.

- **SMS Manager III Senoidal** usa o monitor USB existente, os controles de proteção e o histórico `history.sqlite3`. A identificação Cypress é a interface já configurada para este SMS.
- **APC Back-UPS ES 600** usa consultas NIS somente leitura ao `apcupsd` local na porta 3551. Exibe carga elétrica, autonomia informada, tensão de entrada, bateria e dados disponíveis no APC. O histórico é separado por número de série USB.
- Outros fabricantes conhecidos podem aparecer como candidatos sem perfil ativo. A descoberta não identifica todo nobreak USB possível. Quando há vários dispositivos da mesma família e uma única fonte de leitura, o painel evita atribuir leituras a unidades sem identificação individual.

A API legada `/api/state` e `/api/history` continua atendendo o SMS. O painel usa `/api/devices`, `/api/device-state?device=apc` e `/api/history?device=apc&hours=24`. Nenhum comando de controle é enviado ao APC pelo painel.

### Dados do perfil APC

O painel mostra data da bateria (`BATTDATE`), firmware (`FIRMWARE`) e motivo da última transferência (`LASTXFER`). As séries do histórico incluem carga (`LOADPCT`), autonomia estimada (`TIMELEFT`), tensão da bateria (`BATTV`), potência nominal (`NOMPOWER`) e a contagem de transferências (`NUMXFERS`). A contagem aparece em Saúde da comunicação desde a inicialização do apcupsd. A potência nominal é uma especificação do equipamento e pode permanecer constante. Para períodos agregados, a contagem usa o máximo observado no intervalo e as demais séries usam médias. O campo de última entrada usa `LINEV`.

### Campos adicionais por modelo

O APC também exibe sensibilidade (SENSE), limites inferior e superior de transferência (LOTRANS e HITRANS), tensão nominal de entrada (NOMINV) e da bateria (NOMBATTV), fabricação (MANDATE), série (SERIALNO), alarme (ALARMDEL), autoteste (SELFTEST), tempo atual em bateria (TONBATT) e limites de desligamento (MBATTCHG e MINTIMEL). São valores informados pelo apcupsd e dependem do modelo. O tempo observado em bateria aparece em Saúde da comunicação e é calculado para o período selecionado. O campo CUMONBATT do APC permanece disponível na API. O painel mostra um traço quando o campo está ausente.

No SMS, o quadro USB informa bypass, boost, bateria baixa e flags de estado. Esses campos aparecem em Informações do equipamento. A última entrada e a frequência de saída já aparecem nos cartões de visão geral. A potência bruta continua sem calibração validada. O quadro decodificado não fornece corrente de saída ou tensão da bateria.

### Leituras nos títulos

Os títulos dos gráficos mostram a leitura atual, com unidade, quando a comunicação está válida. Os pontos e dicas ao passar o mouse continuam representando o histórico do período selecionado. A carga elétrica do APC é o percentual da capacidade nominal de saída utilizado pela carga conectada. O gráfico de frequência de saída do SMS usa o campo Hz do quadro USB e o histórico existente.

### Indicadores de diagnóstico SMS

Os cartões de estado mostram o valor atual sem interação. As flags permanecem na API para diagnóstico técnico e não aparecem no painel. Bypass, boost e bateria baixa são booleanos (0 ou 1). As flags ocupam um byte (0 a 255); somente os bits interpretados pelo decodificador têm descrição. A potência ocupa 16 bits no quadro e o decodificador divide por 10. A faixa representável não garante uma medição válida ou unidade conhecida. Os cartões são somente informativos.

### Informações completas do equipamento

A tabela lista todos os campos da resposta NIS do APC, incluindo metadados do apcupsd e códigos originais. Campos desconhecidos são apresentados pelo código. No SMS, a tabela lista todos os campos produzidos pelo decodificador do quadro USB, incluindo flags e valores derivados. O horário da leitura é registrado pelo servidor. Os campos refletem a leitura válida atual. O SMS não fornece todos os possíveis dados internos do equipamento pelo quadro conhecido.
