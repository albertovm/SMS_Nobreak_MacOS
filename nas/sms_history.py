#!/usr/bin/env python
# -*- coding: utf-8 -*-
"""Bounded persistent UPS history. Compatible with the NAS Python 2.7."""
from __future__ import print_function
import calendar
import datetime
import json
import os
import sqlite3
import threading
import time

ROOT = os.path.dirname(os.path.abspath(__file__))
DB = os.path.join(ROOT, 'history.sqlite3')
INTERVAL = 30
RETENTION = 30 * 86400

def connect(db_path=None):
    db = sqlite3.connect(db_path or DB, timeout=10)
    db.row_factory = sqlite3.Row
    return db

def init(db_path=None):
    db = connect(db_path)
    try:
        db.executescript("""
        CREATE TABLE IF NOT EXISTS samples (
          ts INTEGER PRIMARY KEY, valid INTEGER NOT NULL, battery INTEGER,
          charge REAL, vin REAL, vout REAL, hz REAL, temp REAL, power_raw REAL,
          flags INTEGER, boost INTEGER, bypass INTEGER, low_battery INTEGER,
          source_ts TEXT);
        CREATE TABLE IF NOT EXISTS events (
          id INTEGER PRIMARY KEY AUTOINCREMENT, ts INTEGER NOT NULL,
          kind TEXT NOT NULL, message TEXT NOT NULL);
        CREATE INDEX IF NOT EXISTS events_ts ON events(ts);
        CREATE UNIQUE INDEX IF NOT EXISTS events_unique ON events(ts,kind,message);
        """)
        columns = [r['name'] for r in db.execute('PRAGMA table_info(samples)')]
        for column in ('current_a', 'load_pct', 'runtime_min', 'battery_v', 'nominal_watts', 'transfer_count'):
            if column not in columns:
                db.execute('ALTER TABLE samples ADD COLUMN %s REAL' % column)
        db.commit()
    finally:
        db.close()
    os.chmod(db_path or DB, 0o600)

def age_seconds(stamp, now):
    try:
        text = stamp.rstrip('Z').split('.')[0]
        return now - calendar.timegm(datetime.datetime.strptime(text, '%Y-%m-%dT%H:%M:%S').timetuple())
    except (ValueError, TypeError, AttributeError):
        return float('inf')

def read_status():
    try:
        with open(os.path.join(ROOT, 'status.json')) as f:
            return json.load(f)
    except (IOError, ValueError):
        return {}

def sample(now=None, record=None, db_path=None):
    now = int(time.time() if now is None else now)
    s = read_status() if record is None else record
    m = s.get('measurements') or {}
    valid = s.get('communication') == 'ok' and 0 <= age_seconds(s.get('timestamp'), now) <= 12
    battery = int(bool(m.get('on_battery'))) if valid else None
    values = [m.get(k) if valid else None for k in
              ('battery_charge','input_voltage','output_voltage','output_frequency',
               'temperature','output_power_raw_scaled','status_flags','boost','bypass','low_battery')]
    db = connect(db_path)
    try:
        prev = db.execute('SELECT ts,valid,battery FROM samples ORDER BY ts DESC LIMIT 1').fetchone()
        # Only a validated measured output current may populate this field.
        current = m.get('output_current_a') if valid else None
        db.execute('''INSERT OR REPLACE INTO samples
                   (ts,valid,battery,charge,vin,vout,hz,temp,power_raw,flags,boost,bypass,
                    low_battery,source_ts,current_a,load_pct,runtime_min,battery_v,nominal_watts,transfer_count)
                   VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)''',
                   [now, int(valid), battery] + values + [s.get('timestamp'), current,
                    m.get('load_percent') if valid else None, m.get('runtime_minutes') if valid else None,
                    m.get('battery_voltage') if valid else None,
                    m.get('nominal_watts') if valid else None, m.get('transfer_count') if valid else None])
        def event(kind, message):
            if isinstance(message, bytes):
                message = message.decode('utf-8')
            db.execute('INSERT INTO events(ts,kind,message) VALUES (?,?,?)', (now,kind,message))
        if prev is not None and now-prev['ts'] > INTERVAL*2:
            event('collection', 'Coleta retomada após intervalo sem registros.')
        if record is not None:
            if prev is None or bool(prev['valid']) != bool(valid):
                event('communication', 'Comunicação restabelecida.' if valid else 'Comunicação indisponível.')
            if prev is not None and prev['valid'] and valid and 0 < now-prev['ts'] <= INTERVAL*2 and bool(prev['battery']) != bool(battery):
                event('power', 'Nobreak passou a operar em bateria.' if battery else 'Rede elétrica restabelecida.')
        # The USB service records transitions at its own polling rate.
        # Import those events so short power interruptions are retained.
        try:
            if record is not None:
                raise IOError('no SMS log for this profile')
            with open(os.path.join(ROOT, 'service-events.log'), 'rb') as f:
                f.seek(max(0, os.fstat(f.fileno()).st_size-65536))
                for line in f:
                    try:
                        item = json.loads(line)
                        if item.get('kind') not in ('power','communication'):
                            continue
                        ts = calendar.timegm(time.strptime(item['time'], '%Y-%m-%dT%H:%M:%SZ'))
                        if ts >= now-RETENTION:
                            db.execute('INSERT OR IGNORE INTO events(ts,kind,message) VALUES (?,?,?)',
                                       (ts,item['kind'],item['message']))
                    except (ValueError, KeyError, TypeError):
                        pass
        except IOError:
            pass
        db.execute('DELETE FROM samples WHERE ts < ?', (now-RETENTION,))
        db.execute('DELETE FROM events WHERE ts < ?', (now-RETENTION,))
        db.commit()
    finally:
        db.close()

def worker():
    while True:
        try:
            sample()
        except Exception:
            # Keep the panel and API available if history storage is temporarily unavailable.
            import traceback
            traceback.print_exc()
        time.sleep(INTERVAL)

def start():
    init()
    t = threading.Thread(target=worker)
    t.daemon = True
    t.start()

def query(hours, db_path=None):
    now = int(time.time())
    since = now - hours*3600
    bucket = max(INTERVAL, int((hours*3600 + 599)//600))
    db = connect(db_path)
    try:
        rows = db.execute("""SELECT (ts / ?) * ? AS ts, COUNT(*) AS n,
          SUM(valid) AS valid, SUM(CASE WHEN valid=1 AND battery=1 THEN 1 ELSE 0 END) AS battery_samples,
          AVG(charge) AS charge, AVG(vin) AS vin, AVG(vout) AS vout,
          AVG(hz) AS hz, AVG(temp) AS temp, AVG(power_raw) AS power_raw,
          AVG(current_a) AS current_a, AVG(load_pct) AS load_pct,
          AVG(runtime_min) AS runtime_min, AVG(battery_v) AS battery_v,
          AVG(nominal_watts) AS nominal_watts, MAX(transfer_count) AS transfer_count,
          MIN(vin) AS vin_min, MAX(vin) AS vin_max, MAX(temp) AS temp_max
          FROM samples WHERE ts>=? GROUP BY (ts / ?) ORDER BY ts""",
          (bucket,bucket,since,bucket)).fetchall()
        stats = db.execute("""SELECT COUNT(*) AS n, COALESCE(SUM(valid),0) AS valid,
          COALESCE(SUM(CASE WHEN valid=1 AND battery=1 THEN 1 ELSE 0 END),0) AS battery_samples
          FROM samples WHERE ts>=?""", (since,)).fetchone()
        last = db.execute('SELECT MAX(ts) FROM samples WHERE valid=1').fetchone()[0]
        events = db.execute('SELECT ts,kind,message FROM events WHERE ts>=? ORDER BY ts DESC,id DESC LIMIT 200', (since,)).fetchall()
        return {'points':[dict(r) for r in rows], 'events':[dict(r) for r in events],
                'stats':dict(stats), 'last_valid':last, 'bucket_seconds':bucket,
                'interval_seconds':INTERVAL, 'retention_days':30, 'now':now}
    finally:
        db.close()
