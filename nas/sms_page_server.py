#!/usr/bin/env python
# -*- coding: utf-8 -*-
from __future__ import print_function
from BaseHTTPServer import HTTPServer, BaseHTTPRequestHandler
from SocketServer import ThreadingMixIn
from urlparse import urlparse, parse_qs
import os, json, time, subprocess, threading, sys, errno
import sms_history
import device_profiles
import socket

BASE = os.path.dirname(os.path.abspath(__file__))
CONFIG = BASE + '/config.json'
LOG = BASE + '/service-events.log'
BIND = '192.168.2.120'

def cfg():
    with open(CONFIG) as f:
        return json.load(f)

def save(c):
    t = CONFIG + '.tmp'
    with open(t, 'w') as f:
        json.dump(c, f)
    os.chmod(t, 0o600)
    os.rename(t, CONFIG)

def event(kind, msg):
    with open(LOG, 'a') as f:
        f.write(json.dumps({'time':time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
                            'kind':kind,'message':msg})+'\n')

def alive(pf, mark):
    try:
        p = int(open(BASE+'/'+pf).read().strip())
        os.kill(p, 0)
        return mark in open('/proc/%d/cmdline'%p).read().replace('\x00',' ')
    except (IOError, OSError, ValueError):
        return False

def sig(pf, mark):
    try:
        if alive(pf, mark):
            os.kill(int(open(BASE+'/'+pf).read().strip()), 15)
    except (IOError, OSError, ValueError):
        pass

def action(a):
    c = cfg()
    if a in ('start','restart'):
        c.update({'sms_enabled':True,'failure_count':0,'stop_reason':''})
        save(c)
        if a == 'restart':
            sig('sms-monitor.pid','sms_app_service.py')
            sig('sms-apc-bridge.pid','apc_status_bridge.py')
            time.sleep(2)
        subprocess.Popen(['/bin/sh',BASE+'/start-services.sh'], stdout=open(os.devnull,'w'),
                         stderr=subprocess.STDOUT, close_fds=True)
        event('service','SMS iniciado/reiniciado pelo painel')
    elif a == 'stop':
        c.update({'sms_enabled':False,'stop_reason':'manual'})
        save(c)
        sig('sms-monitor.pid','sms_app_service.py')
        sig('sms-apc-bridge.pid','apc_status_bridge.py')
        event('service','SMS parado pelo painel')

def clients():
    try:
        p = subprocess.Popen(['/bin/netstat','-nt'], stdout=subprocess.PIPE, stderr=open(os.devnull,'w'))
        lines = p.communicate()[0].splitlines()
        result = set()
        for line in lines:
            x = line.split()
            if len(x)>=6 and ':18080' in x[3] and x[5]=='ESTABLISHED':
                ip = x[4].rsplit(':',1)[0]
                if not ip.startswith('127.'):
                    result.add(ip)
        return sorted(result)
    except (IOError, OSError):
        return []

def state():
    logs = []
    try:
        with open(LOG,'rb') as f:
            f.seek(max(0, os.fstat(f.fileno()).st_size-65536))
            for line in f:
                try: logs.append(json.loads(line))
                except ValueError: pass
    except IOError:
        pass
    return {'status':sms_history.read_status(), 'config':cfg(),
            'sms_running':alive('sms-monitor.pid','sms_app_service.py'),
            'bridge_running':alive('sms-apc-bridge.pid','apc_status_bridge.py'),
            'clients':clients(), 'logs':logs[-100:]}

class Server(ThreadingMixIn, HTTPServer):
    daemon_threads = True
    allow_reuse_address = True
    def handle_error(self, request, client_address):
        exc = sys.exc_info()[1]
        if isinstance(exc, (IOError, OSError)) and getattr(exc, 'errno', None) in (errno.EPIPE, errno.ECONNRESET):
            return
        HTTPServer.handle_error(self, request, client_address)

class Handler(BaseHTTPRequestHandler):
    def sendbody(self, body, content_type, code=200):
        self.send_response(code)
        self.send_header('Content-Type',content_type)
        self.send_header('Cache-Control','no-store')
        self.send_header('X-Content-Type-Options','nosniff')
        self.send_header('Content-Length',str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def sendj(self, obj, code=200):
        self.sendbody(json.dumps(obj).encode('ascii'),'application/json',code)

    def do_GET(self):
        u = urlparse(self.path)
        try:
            if u.path in ('/','/home.html'):
                with open(BASE+'/sms_dashboard.html','rb') as f:
                    self.sendbody(f.read(),'text/html; charset=utf-8')
            elif u.path == '/api/state':
                self.sendj(state())
            elif u.path == '/api/devices':
                self.sendj({'server':socket.gethostname(), 'devices':device_profiles.devices()})
            elif u.path == '/api/device-state':
                device = parse_qs(u.query).get('device',[''])[0]
                found = dict((d['id'],d) for d in device_profiles.devices())
                if device not in found:
                    self.sendj({'error':'dispositivo ausente'},404)
                elif not found[device]['supported']:
                    self.sendj({'error':'perfil sem leitura individual validada'},409)
                elif device == 'sms':
                    d = state()
                    d['profile'] = 'sms'
                    self.sendj(d)
                elif device == 'apc':
                    self.sendj(device_profiles.apc_state())
                else:
                    self.sendj({'error':'perfil indisponível'},404)
            elif u.path == '/api/history':
                hours = int(parse_qs(u.query).get('hours',['24'])[0])
                if hours not in (1,12,24,168,720):
                    raise ValueError('período inválido')
                device = parse_qs(u.query).get('device',['sms'])[0]
                if device == 'sms':
                    self.sendj(sms_history.query(hours))
                elif device == 'apc':
                    self.sendj(device_profiles.apc_history(hours))
                else:
                    self.sendj({'error':'perfil indisponível'},404)
            else:
                self.send_error(404)
        except (IOError, OSError):
            return
        except Exception as e:
            self.sendj({'error':str(e)},500)

    def do_POST(self):
        ip = self.client_address[0]
        if not ip.startswith('192.168.2.') and ip not in ('127.0.0.1',BIND):
            self.send_error(403)
            return
        try:
            n = int(self.headers.get('Content-Length','0'))
            if not 0 < n <= 8192:
                raise ValueError('tamanho inválido')
            d = json.loads(self.rfile.read(n))
            if self.path == '/api/service' and d.get('action') in ('start','stop','restart'):
                action(d['action'])
            elif self.path == '/api/config':
                c = cfg()
                t = float(d.get('threshold',c['threshold']))
                delay = int(d.get('delay_minutes',c['delay_minutes']))
                tries = int(d.get('max_attempts',c['max_attempts']))
                if not 1<=t<=100 or not 1<=delay<=1440 or not 1<=tries<=100:
                    raise ValueError('valores fora do limite')
                c.update({'shutdown_enabled':bool(d.get('shutdown_enabled',False)),
                          'threshold':t,'delay_minutes':delay,'max_attempts':tries})
                save(c)
                event('config','Configuração atualizada')
                subprocess.Popen(['/bin/sh',BASE+'/start-services.sh'],stdout=open(os.devnull,'w'),
                                 stderr=subprocess.STDOUT,close_fds=True)
            else:
                self.send_error(404)
                return
            self.sendj({'ok':True})
        except Exception as e:
            self.sendj({'ok':False,'error':str(e)},400)

    def log_message(self, *args):
        pass

if __name__ == '__main__':
    sms_history.start()
    device_profiles.start()
    lan = Server((BIND,18080),Handler)
    local = Server(('127.0.0.1',18080),Handler)
    t = threading.Thread(target=local.serve_forever)
    t.daemon = True
    t.start()
    lan.serve_forever()
