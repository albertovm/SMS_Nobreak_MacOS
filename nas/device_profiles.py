#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""Read-only USB discovery and model-specific telemetry for the NAS dashboard."""
from __future__ import print_function
import datetime
import hashlib
import os
import re
import socket
import struct
import threading
import time
import sms_history

ROOT = os.path.dirname(os.path.abspath(__file__))
USB = '/sys/bus/usb/devices'
LOCK = threading.Lock()
APC_RECORD = {}
APC_DEVICE = None
APC_DB = None

def text_file(path):
    try:
        with open(path) as f:
            return f.read().strip()
    except IOError:
        return ''

def discover():
    found = []
    try:
        ports = sorted(os.listdir(USB))
    except OSError:
        return found
    for port in ports:
        if not re.match(r'^\d+-[\d.]+$', port):
            continue
        path = os.path.join(USB, port)
        vid, pid = text_file(path+'/idVendor'), text_file(path+'/idProduct')
        if not vid or not pid:
            continue
        product = text_file(path+'/product')
        if (vid,pid) == ('04b4','5500'):
            profile, label = 'sms', 'SMS Manager III Senoidal'
        elif vid == '051d':
            profile, label = 'apc', 'APC '+product if product else 'APC USB'
        elif vid in ('0463','0764','09ae','10af','0665'):
            profile, label = 'unsupported', product or ('USB '+vid+':'+pid)
        else:
            continue
        found.append({'port':port,'vendor':vid,'product_id':pid,'product':product,
                      'serial':text_file(path+'/serial'),'profile':profile,'name':label})
    counts = {}
    for d in found:
        profile = d['profile']
        counts[profile] = counts.get(profile,0)+1
        if profile in ('sms','apc') and counts[profile] == 1:
            d['id'], d['supported'] = profile, True
        else:
            d['id'], d['supported'] = profile+'-'+d['port'], False
    for d in found:
        if d['profile']=='sms' and counts.get('sms',0)>1:
            d['supported'] = False
    return found

def recv_exact(sock, length):
    data = b''
    while len(data) < length:
        part = sock.recv(length-len(data))
        if not part:
            raise IOError('Resposta NIS incompleta')
        data += part
    return data

def read_apc():
    # NIS status request only. No UPS control commands are sent.
    sock = socket.create_connection(('127.0.0.1',3551), 3)
    try:
        sock.settimeout(3)
        sock.sendall(struct.pack('!H',6)+b'status')
        chunks, total = [], 0
        while True:
            size = struct.unpack('!H',recv_exact(sock,2))[0]
            if size == 0:
                break
            total += size
            if total > 65536:
                raise IOError('Resposta NIS muito grande')
            chunks.append(recv_exact(sock,size))
        text = b''.join(chunks).decode('utf-8','replace')
    finally:
        sock.close()
    fields = {}
    for line in text.splitlines():
        if ':' in line:
            k,v = line.split(':',1)
            fields[k.strip()] = v.strip()
    return fields

def number(fields, key):
    try:
        return float(fields[key].split()[0])
    except (KeyError, ValueError, IndexError):
        return None

def apc_record(fields):
    status = fields.get('STATUS','')
    if not status or 'COMMLOST' in status or 'NOBATT' in status:
        return {'communication':'unavailable','measurements':None}
    return {'communication':'ok','raw_fields':fields,'measurements':{
        'on_battery':'ONBATT' in status, 'low_battery':'LOWBATT' in status,
        'ups_ok':'ONLINE' in status or 'ONBATT' in status,
        'battery_charge':number(fields,'BCHARGE'), 'input_voltage':number(fields,'LINEV'),
        'last_input_voltage':number(fields,'LINEV'), 'output_voltage':number(fields,'OUTPUTV'),
        'output_frequency':number(fields,'LINEFREQ'), 'temperature':number(fields,'ITEMP'),
        'load_percent':number(fields,'LOADPCT'), 'runtime_minutes':number(fields,'TIMELEFT'),
        'battery_voltage':number(fields,'BATTV'), 'nominal_watts':number(fields,'NOMPOWER'),
        'transfer_count':number(fields,'NUMXFERS'), 'battery_date':fields.get('BATTDATE'),
        'firmware':fields.get('FIRMWARE'), 'last_transfer_reason':fields.get('LASTXFER'),
        'model':fields.get('MODEL'), 'status_text':status,
        'sensitivity':fields.get('SENSE'), 'low_transfer_voltage':number(fields,'LOTRANS'),
        'high_transfer_voltage':number(fields,'HITRANS'), 'nominal_input_voltage':number(fields,'NOMINV'),
        'nominal_battery_voltage':number(fields,'NOMBATTV'), 'manufacture_date':fields.get('MANDATE'),
        'serial_number':fields.get('SERIALNO'), 'alarm_setting':fields.get('ALARMDEL'),
        'self_test':fields.get('SELFTEST'), 'seconds_on_battery':number(fields,'TONBATT'),
        'total_seconds_on_battery':number(fields,'CUMONBATT'),
        'shutdown_charge_percent':number(fields,'MBATTCHG'),
        'shutdown_runtime_minutes':number(fields,'MINTIMEL'),
        'output_current_a':None, 'output_power_raw_scaled':None,
        'power_source':'battery' if 'ONBATT' in status else 'utility'}}

def worker():
    global APC_RECORD, APC_DEVICE, APC_DB
    initialized = set()
    while True:
        try:
            devices = [d for d in discover() if d['profile']=='apc']
            record = {'communication':'unavailable','measurements':None}
            active, db = None, None
            if len(devices)==1:
                active = devices[0]['id']
                identity = devices[0]['serial'] or ('port-'+devices[0]['port'])
                digest = hashlib.sha256(identity.encode('utf-8')).hexdigest()[:16]
                db = os.path.join(ROOT,'apc-history-'+digest+'.sqlite3')
                try:
                    fields = read_apc()
                    # Match the NIS serial when the USB descriptor exposes one.
                    serial = devices[0]['serial']
                    if not serial or not fields.get('SERIALNO') or serial == fields['SERIALNO']:
                        record = apc_record(fields)
                except (IOError, OSError, ValueError, struct.error):
                    pass
            record['timestamp'] = datetime.datetime.utcnow().isoformat()+'Z'
            with LOCK:
                APC_RECORD, APC_DEVICE, APC_DB = record, active, db
            if db:
                if db not in initialized:
                    sms_history.init(db)
                    initialized.add(db)
                sms_history.sample(record=record, db_path=db)
        except Exception:
            import traceback
            traceback.print_exc()
        time.sleep(sms_history.INTERVAL)

def start():
    t = threading.Thread(target=worker)
    t.daemon = True
    t.start()

def devices():
    found = discover()
    with LOCK:
        rec, active = APC_RECORD, APC_DEVICE
    for d in found:
        if d['profile']=='apc' and d['id']==active:
            model = (rec.get('measurements') or {}).get('model')
            if model:
                d['name'] = 'APC '+model
        if d['profile']=='apc' and d['id'] != active:
            d['supported'] = False
    return found

def apc_state():
    with LOCK:
        record, active = APC_RECORD, APC_DEVICE
    return {'status':record,'profile':'apc','supported':bool(active),'logs':[],
            'clients':[],'config':{},'sms_running':False,'bridge_running':False}

def apc_history(hours):
    with LOCK:
        db = APC_DB
    if not db:
        raise IOError('APC indisponível')
    return sms_history.query(hours, db)
