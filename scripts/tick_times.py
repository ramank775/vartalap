#!/usr/bin/env python3
"""How long the double tick takes, step by step, from the RECEIVING phone's
tester log (Settings > Help). See docs/TICK_LATENCY.md.

    scripts/tick_times.py vartalap-log.txt [more logs]      the table
    scripts/tick_times.py --each vartalap-log.txt           and every message
    scripts/tick_times.py --selftest

One row per delivery receipt. "tick" is on the server's clock at both ends, so
it is exact, and the receipt's ack, stamped by the server between our send and
its answer, says how far off the phone's clock is. Google's own stamp is taken
as it is. Builds up to 108 lack some lines: their steps stay empty and all of
it, the tick too, is on the phone's clock, right or not.
"""
import re
import sys
from datetime import datetime, timezone

LINE = re.compile(r'(\d{4}-\S+Z) \[(\w+)/(\w+)\] (.*)')
STEPS = [
    ('push', 'message to wake, all of it'),
    ('to_google', '  server to Google'),
    ('google', '  Google to phone'),
    ('start', '  app start to our code'),
    ('engine', '    load the Flutter engine'),
    ('info', '    app info, logs'),
    ('files', '    settings, folders'),
    ('session', '    sign-in from secure storage'),
    ('plugins', '    jobs, notifications'),
    ('register', '    take the push'),
    ('open', 'open the chats'),
    ('pull', 'fetch from the server'),
    ('store', 'decrypt and store'),
    ('seal', 'make the receipt'),
    ('send', 'send the receipt'),
    ('tick', 'TICK'),
]
QUIET = 3600  # s without a word from the server: the phone was idle


def rows(lines):
    """The receipts in one log, each with its steps in ms."""
    state, wake, stored, waiting = 'closed', {}, {}, {}
    network, last_word, cold = {}, {}, {}
    for line in lines:
        m = LINE.match(line)
        if not m:
            continue
        try:
            at = datetime.fromisoformat(m[1].replace('Z', '+00:00')).timestamp() * 1000
        except ValueError:
            continue
        engine, tag, text = m[2], m[3], m[4]
        w = wake.get(engine)
        if tag == 'start' and 'build ' in text:
            cold[engine] = at
            if engine == 'app':
                state = 'on screen'
        elif tag == 'lifecycle':
            state = {'resumed': 'on screen', 'paused': 'background'}.get(text, state)
        elif tag == 'network' and text.startswith('report: '):
            network['app'] = text[8:]
        elif (tag, text) == ('push', 'wake'):
            # a wake still being handled takes this one along
            if not w or w.get('done') or at - w['wake'] > 30000:
                fresh = at - cold.get(engine, 0) < 3000
                w = wake[engine] = {'wake': at, 'cold': fresh}
        elif text.startswith('wake times: ') and w and 'received' not in w:
            for key, value in re.findall(r'(\w+)=(\S+)', text):
                w[key] = int(value) if value.isdigit() else value
            if engine == 'native':
                # no start line of its own: the push started its process, or not
                w['cold'] = w['received'] - w['process'] < 3000
        elif text.startswith('account opened') and w and 'opened' not in w:
            w['opened'] = at
            w['steps'] = {k: int(v) for k, v in re.findall(r'(\w+)=(\d+)', text)}
        elif (a := re.match(r'Sync: answered after (\d+) ms', text)) and w:
            w.setdefault('pull', int(a[1]))
            w.setdefault('answered', at)
        elif a := re.match(r'Sync: pulled \d+ frames, pointer (\d+) -> (\d+)', text):
            if a[1] != a[2]:
                stored[engine] = {'marker': int(a[2]), 'at': at, 'wake': w}
        elif a := re.match(r'ChatService: (\w+) receipt op=(\S+) up to (\d+)', text):
            if a[1] == 'delivery':
                waiting[a[2]] = {'marker': int(a[3]), 'queued': at, 'engine': engine}
        elif a := re.match(r'SyncScheduler: sent op=(\S+)', text):
            old = stored.get(engine)
            if a[1] not in waiting and engine == 'wake' and old and 'used' not in old:
                # builds up to 108 do not say which op is the receipt: in a
                # wake it is the first one out
                old['used'] = True
                waiting[a[1]] = {'marker': old['marker'], 'engine': engine}
            if a[1] in waiting:
                waiting[a[1]].setdefault('sent', at)
        elif a := re.match(r'SyncScheduler: ack op=(\S+) ok(?: at (\d+))?', text):
            r = waiting.pop(a[1], None)
            if not r or 'sent' not in r:
                continue
            # server's clock less the phone's
            off = int(a[2]) - (at + r['sent']) / 2 if a[2] else 0
            row = {'when': at, 'send': at - r['sent'], 'off': off,
                   'tick': (int(a[2]) if a[2] else at) - r['marker']}
            quiet = r['marker'] - last_word.get('at', 0) > QUIET * 1000
            last_word['at'] = r['marker']
            w = (stored.get(engine) or {}).get('wake')
            net = network.get('app', '?')
            if w and stored[engine]['marker'] >= r['marker'] > w['wake'] - 600000 \
                    and at - w['wake'] < 30000:
                w['done'] = True
                net = w.get('network', '?')
                row['push'] = w['wake'] + off - r['marker']
                if 'received' in w:
                    # a push to a closed app starts its process first
                    came = min(w['process'], w['received']) if w['cold'] else w['received']
                    row['start'] = w['wake'] - came
                    if w['sent']:
                        row['to_google'] = w['sent'] - r['marker']
                        row['google'] = came + off - w['sent']
                if (w['cold'] or engine == 'native') and 'opened' in w:
                    row['open'] = w['opened'] - w['wake']
                    for key in ('info', 'files', 'session', 'plugins', 'push'):
                        if key in w['steps']:
                            row['register' if key == 'push' else key] = w['steps'][key]
                    if 'dart' in w['steps'] and 'engine' in w:
                        row['engine'] = w['steps']['dart'] - w['engine']
                if 'pull' in w:
                    row['pull'] = w['pull']
                    row['store'] = stored[engine]['at'] - w['answered']
                else:  # opening, fetching and storing in one
                    row['pull'] = stored[engine]['at'] - w['wake']
                row['seal'] = r['sent'] - stored[engine]['at']
            if engine in ('wake', 'native'):
                case = 'closed, app started for it' if w and w['cold'] else 'closed, already started'
                if engine == 'native':
                    case += ', without Flutter'
            else:
                case = state
            row['case'] = case + (', idle over an hour' if quiet else '')
            row['net'] = net
            if 0 <= row['tick'] < 600000:
                yield row


def rank(values, q):
    values = sorted(values)
    return values[max(0, -int(-q * len(values) // 1) - 1)]


def table(found):
    out = []
    for case in sorted({(r['case'], r['net']) for r in found}):
        those = [r for r in found if (r['case'], r['net']) == case]
        out.append(f'\n{case[0]} ({case[1]}): {len(those)} messages')
        out.append(f"  {'step':<28}{'median':>8}{'p95':>8}   ms")
        for key, name in STEPS:
            values = [r[key] for r in those if key in r]
            if values:
                few = f'   ({len(values)} of them)' if len(values) < len(those) else ''
                out.append(f'  {name:<28}{rank(values, .5):>8.0f}{rank(values, .95):>8.0f}{few}')
    return '\n'.join(out)


def selftest():
    t0 = 1798457730000  # the message, on the server's clock

    def line(ms, what):
        stamp = datetime.fromtimestamp((t0 + ms) / 1000, timezone.utc)
        return f"{stamp.isoformat(timespec='microseconds').replace('+00:00', 'Z')} {what}"
    # the phone's clock is right here; below it is 1 s slow
    new = [
        line(1500, '[wake/start] Android ?, ?, build 3.3.1+109'),
        line(1600, '[wake/push] wake'),
        line(1605, f'[wake/push] wake times: sent={t0 + 200} received={t0 + 900} '
                   f'process={t0 + 800} engine={t0 + 950} network=mobile'),
        line(1900, f'[wake/start] account opened dart={t0 + 1200} info=60 files=20 '
                   'session=250 plugins=30 push=45 account=290'),
        line(2300, '[wake/print] Sync: answered after 390 ms'),
        line(2350, f'[wake/print] Sync: pulled 2 frames, pointer {t0 - 9} -> {t0}'),
        line(2360, f'[wake/print] ChatService: delivery receipt op=a-1 up to {t0}'),
        line(2400, '[wake/print] SyncScheduler: sent op=a-1 kind=chat_payload via=ws attempt=1'),
        line(2500, f'[wake/print] SyncScheduler: ack op=a-1 ok at {t0 + 2450}'),
    ]
    (row,) = rows(new)
    want = dict(push=1600, to_google=200, google=600, start=800, open=300,
                engine=250, info=60, files=20, session=250, plugins=30, register=45,
                pull=390, store=50, seal=50, send=100, tick=2450, net='mobile',
                off=0, case='closed, app started for it, idle over an hour')
    got = {k: round(v) if isinstance(v, float) else v for k, v in row.items() if k != 'when'}
    assert got == want, got
    (slow,) = rows([l.replace(f'ok at {t0 + 2450}', f'ok at {t0 + 3450}') for l in new])
    assert round(slow['push']) == 2600 and round(slow['google']) == 1600, slow
    old = [l.replace(f' ok at {t0 + 2450}', ' ok') for l in new
           if not re.search('wake times|account|answered|receipt', l)]
    (row,) = rows(old)
    assert round(row['tick']) == 2500 and round(row['pull']) == 750, row
    # a wake by NativeWake.kt: no engine, and it logs no more than this
    native = [
        line(900, '[native/push] wake'),
        line(910, f'[native/push] wake times: sent={t0 + 200} received={t0 + 890} '
                  f'process={t0 + 500} network=wifi'),
        line(930, '[native/start] account opened session=18'),
        line(1330, '[native/print] Sync: answered after 390 ms'),
        line(1340, f'[native/print] Sync: pulled 2 frames, pointer {t0 - 9} -> {t0}'),
        line(1342, f'[native/print] ChatService: delivery receipt op=a-1 up to {t0}'),
        line(1345, '[native/print] SyncScheduler: sent op=a-1'),
        line(1445, f'[native/print] SyncScheduler: ack op=a-1 ok at {t0 + 1395}'),
        line(1460, '[native/push] done'),
    ]
    (row,) = rows(native)
    want = dict(push=900, to_google=200, google=300, start=400, open=30, session=18, pull=390,
                store=10, seal=5, send=100, tick=1395, net='wifi', off=0,
                case='closed, app started for it, without Flutter, idle over an hour')
    got = {k: round(v) if isinstance(v, float) else v for k, v in row.items() if k != 'when'}
    assert got == want, got
    # a read receipt is no tick
    assert not list(rows([l.replace('delivery receipt', 'read receipt').replace('wake/', 'app/')
                          for l in new]))
    assert rank([1, 2, 3, 4], .5) == 2 and rank(range(100), .95) == 94
    print('ok')


if __name__ == '__main__':
    args = [a for a in sys.argv[1:] if not a.startswith('--')]
    if '--selftest' in sys.argv:
        selftest()
        sys.exit()
    if not args:
        sys.exit(__doc__)
    everything = []
    for path in args:
        with open(path, errors='replace') as f:
            everything += rows(f)
    if '--each' in sys.argv:
        for r in everything:
            when = datetime.fromtimestamp(r['when'] / 1000).strftime('%m-%d %H:%M:%S')
            steps = ' '.join(f"{k}={r[k]:.0f}" for k, _ in STEPS if k in r)
            print(f"{when}  {r['case']} ({r['net']}): {steps}")
    print(table(everything) if everything else 'no delivery receipts in there')
