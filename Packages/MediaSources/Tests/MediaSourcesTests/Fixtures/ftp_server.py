#!/usr/bin/env python3
"""Tiny FTP server for FTPSource tests (stdlib only, IPv4 loopback, passive mode).
usage: ftp_server.py <root> <user> <password>   -> prints the port on stdout"""
import os, socket, sys, threading, time

ROOT, USER, PASSWORD = os.path.realpath(sys.argv[1]), sys.argv[2], sys.argv[3]

def resolve(cwd, arg):
    p = arg if arg.startswith('/') else cwd.rstrip('/') + '/' + arg
    parts = []
    for c in p.split('/'):
        if c in ('', '.'): continue
        if c == '..':
            if parts: parts.pop()
        else: parts.append(c)
    return '/' + '/'.join(parts)

def real(v): return os.path.join(ROOT, v.lstrip('/'))

class Session(threading.Thread):
    def __init__(self, conn):
        super().__init__(daemon=True); self.c = conn; self.f = conn.makefile('rb'); self.cwd = '/'
        self.user = None; self.authed = False; self.pasv = None; self.rest = 0; self.rnfr = None
    def send(self, s): self.c.sendall((s + '\r\n').encode())
    def data(self):
        conn, _ = self.pasv.accept(); self.pasv.close(); self.pasv = None; return conn
    def run(self):
        self.send('220 test ftp')
        try:
            while True:
                line = self.f.readline()
                if not line: break
                line = line.decode('utf-8', 'replace').rstrip('\r\n')
                cmd, _, arg = line.partition(' '); cmd = cmd.upper()
                h = getattr(self, 'do_' + cmd, None)
                if cmd not in ('USER', 'PASS', 'QUIT', 'FEAT') and not self.authed: self.send('530 login first'); continue
                if h: h(arg)
                else: self.send('502 not implemented')
        except (ConnectionError, OSError): pass
        finally: self.c.close()
    def do_USER(self, a): self.user = a; self.send('331 password')
    def do_PASS(self, a):
        if self.user == USER and a == PASSWORD: self.authed = True; self.send('230 ok')
        else: self.send('530 bad login')
    def do_QUIT(self, a): self.send('221 bye'); raise ConnectionError
    def do_FEAT(self, a): self.send('211-feat'); self.send(' MLSD'); self.send(' SIZE'); self.send(' REST STREAM'); self.send(' UTF8'); self.send('211 end')
    def do_OPTS(self, a): self.send('200 ok')
    def do_PWD(self, a): self.send('257 "%s"' % self.cwd)
    def do_TYPE(self, a): self.send('200 ok')
    def do_CWD(self, a):
        v = resolve(self.cwd, a)
        if os.path.isdir(real(v)): self.cwd = v; self.send('250 ok')
        else: self.send('550 no dir')
    def do_EPSV(self, a):
        s = socket.socket(); s.bind(('127.0.0.1', 0)); s.listen(1); self.pasv = s
        self.send('229 Entering Extended Passive Mode (|||%d|)' % s.getsockname()[1])
    def do_PASV(self, a):
        s = socket.socket(); s.bind(('127.0.0.1', 0)); s.listen(1); self.pasv = s; p = s.getsockname()[1]
        self.send('227 Entering Passive Mode (127,0,0,1,%d,%d)' % (p >> 8, p & 255))
    def do_SIZE(self, a):
        p = real(resolve(self.cwd, a))
        if os.path.isfile(p): self.send('213 %d' % os.path.getsize(p))
        else: self.send('550 no file')
    def do_MDTM(self, a):
        p = real(resolve(self.cwd, a))
        if os.path.isfile(p): self.send('213 ' + time.strftime('%Y%m%d%H%M%S', time.gmtime(os.path.getmtime(p))))
        else: self.send('550 no file')
    def do_REST(self, a): self.rest = int(a); self.send('350 ok')
    def listing(self, a, mlsd):
        d = real(resolve(self.cwd, a if a and not a.startswith('-') else '.'))
        if not os.path.isdir(d): self.send('550 no dir'); return
        self.send('150 listing'); conn = self.data(); out = []
        for n in sorted(os.listdir(d)):
            st = os.stat(os.path.join(d, n)); isdir = os.path.isdir(os.path.join(d, n))
            if mlsd:
                out.append('type=%s;size=%d;modify=%s; %s' % ('dir' if isdir else 'file', st.st_size, time.strftime('%Y%m%d%H%M%S', time.gmtime(st.st_mtime)), n))
            else:
                out.append('%s 1 ftp ftp %12d Jan 01 12:00 %s' % ('drwxr-xr-x' if isdir else '-rw-r--r--', st.st_size, n))
        conn.sendall(('\r\n'.join(out) + ('\r\n' if out else '')).encode()); conn.close(); self.send('226 done')
    def do_MLSD(self, a):
        if os.environ.get('FTP_NO_MLSD'): self.send('500 unknown'); return
        self.listing(a, True)
    def do_LIST(self, a): self.listing(a, False)
    def do_RETR(self, a):
        p = real(resolve(self.cwd, a))
        if not os.path.isfile(p): self.send('550 no file'); return
        self.send('150 sending'); conn = self.data(); off = self.rest; self.rest = 0
        try:
            with open(p, 'rb') as fh:
                fh.seek(off)
                while True:
                    b = fh.read(65536)
                    if not b: break
                    conn.sendall(b)
            conn.close(); self.send('226 done')
        except OSError:
            conn.close(); self.send('426 aborted')
    def do_ABOR(self, a): self.send('226 aborted')
    def do_RNFR(self, a):
        p = real(resolve(self.cwd, a))
        if os.path.exists(p): self.rnfr = p; self.send('350 ready')
        else: self.send('550 no file')
    def do_RNTO(self, a):
        if not self.rnfr: self.send('503 RNFR first'); return
        os.rename(self.rnfr, real(resolve(self.cwd, a))); self.rnfr = None; self.send('250 renamed')
    def do_DELE(self, a):
        p = real(resolve(self.cwd, a))
        if os.path.isfile(p): os.remove(p); self.send('250 deleted')
        else: self.send('550 no file')
    def do_RMD(self, a):
        p = real(resolve(self.cwd, a))
        try: os.rmdir(p); self.send('250 removed')
        except OSError: self.send('550 cannot remove')
    def do_NOOP(self, a): self.send('200 ok')

srv = socket.socket(); srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1); srv.bind(('127.0.0.1', 0)); srv.listen(16)
print(srv.getsockname()[1], flush=True)
while True:
    c, _ = srv.accept(); Session(c).start()
