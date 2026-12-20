#!/bin/sh
# Linux, Python 3.9+, Git and a compiled plannotator on PATH (or pass its path).
set -eu
exec python3 -I - "$@" <<'PY'
import json, os, random, shutil, signal, socket, subprocess, sys, tempfile, time
from pathlib import Path
from urllib.request import build_opener, ProxyHandler

os.umask(0o077)
root = Path.cwd() / 'lab'
root.mkdir(exist_ok=True)
active = root / 'active.json'
action = sys.argv[1] if len(sys.argv) > 1 else 'start'
opener = build_opener(ProxyHandler({}))

def stamp(pid):
    try:
        fields = Path(f'/proc/{pid}/stat').read_text().rsplit(') ', 1)[1].split()
        return fields[19] if fields[0] != 'Z' else None
    except FileNotFoundError:
        return None

def stop_one(m):
    pid = m.get('pid')
    if m.get('stamp') and stamp(pid) == m['stamp']:
        if Path(f'/proc/{pid}/exe').resolve() != Path(state['binary']):
            sys.exit('The saved process is not the lab binary. Refusing to signal it.')
        os.kill(pid, signal.SIGTERM)
        for _ in range(100):
            if stamp(pid) != m['stamp']:
                break
            time.sleep(.05)
        else:
            sys.exit('A lab server did not exit. Retry stop.')

def stop():
    for m in state['servers'].values():
        stop_one(m)
    active.unlink(missing_ok=True)

def save():
    tmp = run / 'state.tmp'
    tmp.write_text(json.dumps(state))
    tmp.replace(active)

def env(key):
    h = run / key
    return dict(PATH=f'{run}/bin:/usr/bin:/bin', HOME=str(h), TMPDIR=str(h/'tmp'),
        PLANNOTATOR_DATA_DIR=str(h/'data'), PLANNOTATOR_TEST_SANDBOX=str(h),
        PLANNOTATOR_MACHINE_NAME='All accounts' if key == 'hub' else 'Account '+key,
        PLANNOTATOR_INBOX_PORT=str(servers[key]['port']), PLANNOTATOR_BROWSER='/usr/bin/true',
        PLANNOTATOR_INBOX_CONNECT='0', PLANNOTATOR_INBOX_PHONES='0', PLANNOTATOR_INBOX_NOTES='0',
        PLANNOTATOR_UPDATE_CHECK='0', NO_ANON_PING='1', PLANNOTATOR_RELAY_URL='http://127.0.0.1:9')

def get(key, path):
    with opener.open(servers[key]['url']+'/api/inbox/'+path, timeout=2) as response:
        return json.load(response)

def cli(key, *args):
    m = servers[key]
    if not m['stamp'] or stamp(m['pid']) != m['stamp']:
        raise RuntimeError('Server stopped')
    result = subprocess.run([state['binary'], 'inbox', *args], cwd=run/'sample-project',
        env=env(key), capture_output=True, timeout=25)
    if result.returncode:
        raise RuntimeError(f'{key} {args[0]} failed ({result.returncode})')
    return result.stdout.strip().decode()

def post(key, **data):
    output = cli(key, 'call', 'send_message', json.dumps(data), '--session', 'lab-agent-'+key.lower())
    return json.loads(output)['thread_id']

def start(key):
    (run/key/'tmp').mkdir(parents=True, exist_ok=True)
    with socket.socket() as s:
        for port in random.sample(range(50000, 61000), 100):
            try:
                s.bind(('127.0.0.1',port))
                break
            except OSError:
                continue
        else:
            raise RuntimeError('No free loopback port')
    m = servers[key] = dict(port=port, url=f'http://127.0.0.1:{port}')
    p = subprocess.Popen([state['binary'], 'inbox', '--no-open', '--no-connect'],
        env=env(key), cwd=run/'sample-project', start_new_session=True,
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    m.update(pid=p.pid, stamp=stamp(p.pid))
    if not m['stamp']:
        raise RuntimeError('Cannot track child process')
    save()
    for _ in range(150):
        if p.poll() is not None:
            break
        try:
            health = get(key, 'health')
            if health.get('pid') != p.pid:
                raise RuntimeError('The loopback listener is not our child')
            m.update(machine=health['inbox_id'], version=health['version'])
            return
        except OSError:
            time.sleep(.1)
    raise RuntimeError(f'{key} failed to start')

if action == 'stop':
    if active.exists():
        state = json.loads(active.read_text())
        stop()
    sys.exit()
if action == 'answer':
    state = json.loads(active.read_text())
    run, servers = Path(state['run']), state['servers']
    for key in ('A','B'):
        post(key, reply_to=state['threads'][key], body='Thanks, I will check the details.')
    sys.exit()
if action not in ('start', 'duplicate'):
    sys.exit('Usage: setup.sh start [binary] | duplicate [binary] | answer | stop')
binary = shutil.which(sys.argv[2] if len(sys.argv)>2 else 'plannotator')
if not binary:
    sys.exit('Cannot find plannotator')
if active.exists():
    sys.exit('This folder already has a lab. Run setup.sh stop first.')
with active.open('x') as lock:
    lock.write('{"servers":{}}')
run = Path(tempfile.mkdtemp(dir=root, prefix='run-'))
servers = {}
state = dict(binary=str(Path(binary).resolve()), run=str(run), servers=servers, threads={})
try:
    (run/'bin').mkdir()
    for cmd in ['tailscale','systemctl','gh','xdg-open']:
        (run/'bin'/cmd).symlink_to('/usr/bin/false')
    subprocess.run(['git','init','-q','sample-project'], cwd=run, check=True,
        env=dict(HOME=str(run),PATH='/usr/bin:/bin',GIT_CONFIG_NOSYSTEM='1'))
    for key in ('hub','A','B','C'):
        start(key)
    for key, title, body in [
        ('A','Release notes','Please review the summary before Friday.'),
        ('B','Design notes','Which layout should we use?'),
        ('C','Test checklist','The checklist is ready.'),
        ('B','Launch plan','Which notes should we include?')]:
        state['threads']['same' if title=='Design notes' else key] = post(key, subject=title, body=body)
    if action == 'duplicate':
        # Seed a genuine collision in this run only, before any links exist.
        stop_one(servers['C'])
        log, = (run/'C/data/inbox/projects').glob('*/messages.jsonl')
        record = json.loads(log.read_text())
        if record['kind'] != 'message' or record['id'] != state['threads']['C']:
            raise RuntimeError('Unexpected sample message format')
        target = state['threads']['A']
        record['id'] = record['record']['id'] = record['record']['thread_id'] = target
        log.write_text(json.dumps(record)+'\n')
        state['threads']['C'] = target
        start('C')
        for key in ('A', 'C'):
            thread = get(key, 'threads/'+target)['thread']
            if thread['thread_id'] != target:
                raise RuntimeError('Missing duplicate')
            print('Account', key, 'holds', thread['subject'], 'with ID', target)
    for key in 'ABC':
        offer = cli(key, 'link', '--offer')
        cli('hub','link',offer,'--address',servers[key]['url'],'--back',servers['hub']['url'])
    save()
    expected = {(servers['B' if k == 'same' else k]['machine'], tid)
                for k, tid in state['threads'].items()}
    for _ in range(100):
        listing = get('hub','threads?machines=1')
        rows = {(row.get('machine'), row['thread_id'])
                for section in listing['sections'] for row in section.get('threads', [])}
        if expected <= rows:
            break
        time.sleep(.1)
    else:
        raise RuntimeError('Merged list incomplete')
    print('Open', servers['hub']['url'], 'in a fresh window.', 'Version', servers['hub']['version'])
except BaseException:
    stop()
    raise
PY
