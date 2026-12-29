#!/usr/bin/env python
# -*- coding: utf-8 -*-
from __future__ import print_function
import datetime
import fcntl
import json
import os
import signal
import time
from sms_monitor import USB

ROOT = os.path.dirname(os.path.abspath(__file__))
running = True
previous_state = None


def stop(signum, frame):
    global running
    running = False


def publish(record):
    global previous_state
    m = record.get('measurements') or {}
    current = ('battery' if m.get('on_battery') else 'utility') if record.get('communication') == 'ok' else 'lost'
    messages = []
    if current != previous_state:
        if current == 'lost':
            messages.append(('communication', 'Comunicação USB indisponível.'))
        elif previous_state is None or previous_state == 'lost':
            messages.append(('communication', 'Comunicação USB restabelecida.'))
        if previous_state in ('battery','utility') and current in ('battery','utility'):
            messages.append(('power', 'Nobreak passou a operar em bateria.' if current == 'battery' else 'Rede elétrica restabelecida.'))
        try:
            with open(os.path.join(ROOT, 'service-events.log'), 'a') as log:
                for kind, message in messages:
                    log.write(json.dumps({'time':datetime.datetime.utcnow().strftime('%Y-%m-%dT%H:%M:%SZ'),
                                          'kind':kind,'message':message}) + '\n')
            previous_state = current
        except IOError:
            pass
    web = os.path.join(ROOT, 'SMSMonitor-www')
    m = record.get('measurements') or {}
    available = record['communication'] == 'ok'
    status = ('Bateria' if m.get('on_battery') else 'Rede eletrica') if available else 'Sem comunicacao USB'
    items = [('Estado', status), ('Bateria', ('%.1f %%' % m['battery_charge']) if available else 'Indisponivel'),
             ('Entrada', ('%.1f V' % m['input_voltage']) if available else '--'),
             ('Saida', ('%.1f V' % m['output_voltage']) if available else '--'),
             ('Frequencia', ('%.1f Hz' % m['output_frequency']) if available else '--')]
    rows = ''.join('<div><dt>%s</dt><dd>%s</dd></div>' % pair for pair in items)
    page = '''
<!doctype html><html lang="pt-BR"><head><meta charset="utf-8">
<meta http-equiv="refresh" content="30"><meta http-equiv="Cache-Control" content="no-store">
<meta name="viewport" content="width=device-width,initial-scale=1"><title>SMS Nobreak</title>
<style>body{font:16px system-ui,sans-serif;background:#f3f5f7;color:#182333;margin:0;padding:32px}main{max-width:760px;margin:auto;background:white;padding:28px;border-radius:16px}h1{margin:0 0 8px}p{color:#526174;line-height:1.5}dl div{display:flex;justify-content:space-between;border-bottom:1px solid #e5e9ef;padding:15px 0}dd{font-weight:600;margin:0}#stale{display:none;color:#a32222}</style>
</head><body><main><h1>SMS Nobreak</h1><p>Manager III Senoidal · Monitoramento</p>
<p id="stale">Leitura desatualizada. Aguarde a reconexao.</p><dl id="readings">%s</dl>
<p>Atualizacao UTC: %s</p><p>Consulte a politica de desligamento no painel principal. Autonomia nao estimada sem validacao da curva de descarga.</p>
</main>
<script>(function(){var sampled=%d;function check(){if(Date.now()/1000-sampled>15){document.getElementById('readings').style.display='none';document.getElementById('stale').style.display='block';}}check();setInterval(check,1000);})();</script></body></html>''' % (rows, record['timestamp'], int(time.time()))
    for path, content in [(os.path.join(ROOT, 'status.json'), json.dumps(record)),
                          (os.path.join(web, 'home.html'), page)]:
        with open(path + '.tmp', 'w') as out:
            out.write(content)
        os.chmod(path + '.tmp', 0o644 if path.endswith('.html') else 0o600)
        os.rename(path + '.tmp', path)


def main():
    global running
    failures = 0
    had_failure = False
    os.chdir(ROOT)
    lock = open(os.path.join(ROOT, 'service.lock'), 'a')
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    try:
        while running:
            record = dict(timestamp=datetime.datetime.utcnow().isoformat()+'Z',
                          communication='unavailable', measurements=None)
            usb = None
            try:
                usb = USB()
                unused, record['measurements'] = usb.status()
                record['communication'] = 'ok'
                if had_failure:
                    log = open(os.path.join(ROOT, 'service-events.log'), 'a')
                    log.write(json.dumps({'time': datetime.datetime.utcnow().strftime('%Y-%m-%dT%H:%M:%SZ'),
                        'kind': 'service', 'message': 'Comunicação USB do SMS restabelecida.'}) + '\n')
                    log.close()
                failures = 0
                had_failure = False
            except (IOError, OSError, ValueError) as exc:
                record['error'] = str(exc)
                failures += 1
                had_failure = True
                try:
                    cf = os.path.join(ROOT, 'config.json')
                    cfg = json.load(open(cf))
                    if failures == int(cfg.get('max_attempts', 10)):
                        log = open(os.path.join(ROOT, 'service-events.log'), 'a')
                        log.write(json.dumps({'time': datetime.datetime.utcnow().strftime('%Y-%m-%dT%H:%M:%SZ'),
                            'kind': 'failure', 'message': 'SMS sem comunicação; nova tentativa em 10 minutos.'}) + '\n')
                        log.close()
                except Exception:
                    pass
            finally:
                if usb is not None:
                    usb.close()
            publish(record)
            if running:
                max_attempts = max(1, int(json.load(open(os.path.join(ROOT, 'config.json'))).get('max_attempts', 10)))
                if failures >= max_attempts:
                    # Keep the service alive and publish unavailable status while waiting.
                    until = time.time() + 600
                    record['next_retry_at'] = int(until)
                    record['failure_count'] = failures
                    while running and time.time() < until:
                        record['timestamp'] = datetime.datetime.utcnow().isoformat() + 'Z'
                        publish(record)
                        time.sleep(min(10, max(0, until - time.time())))
                    failures = 0
                else:
                    time.sleep(1)
    finally:
        publish(dict(timestamp=datetime.datetime.utcnow().isoformat()+'Z',
                     communication='unavailable', measurements=None))


if __name__ == '__main__':
    main()
