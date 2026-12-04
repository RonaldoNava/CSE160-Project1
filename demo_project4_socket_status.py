# CSE160 Project 4: temporary, reversible socket status / invalid-fd probe.
# Usage (inside TinyOS container, alongside Node.nc, run.py and TestSim.py):
#   python -u demo_project4_socket_status.py install
#   make micaz sim
#   python -u demo_project4_socket_status.py test
#   python -u demo_project4_socket_status.py restore
#   make micaz sim
# No transport source changes. `install` only adds diagnostic logging to Node.nc.
from __future__ import print_function
import os
import sys
import shutil

SOURCE = 'Node.nc'
BACKUP = 'Node.nc.before_socket_status_probe'
MARKER = 'PROJECT4_API_STATUS_PROBE'


def install():
    if not os.path.isfile(SOURCE):
        raise RuntimeError('Run from project root, where Node.nc is located')
    with open(SOURCE, 'r') as f:
        src = f.read()
    if MARKER in src:
        print('Probe already installed; no changes made')
        return
    if os.path.exists(BACKUP):
        raise RuntimeError('Backup exists but probe not found. Inspect %s first.' % BACKUP)

    global_anchor = '   StreamConnection streamConnections[MAX_NUM_OF_SOCKETS + 1];'
    extra_globals = '''   // PROJECT4_API_STATUS_PROBE: test-only, per-descriptor report suppression.
   bool apiLoggedWouldBlock[MAX_NUM_OF_SOCKETS + 1];
   bool apiLoggedEof[MAX_NUM_OF_SOCKETS + 1];'''
    boot_anchor = '      call testTimer.startPeriodic(200);'
    boot_extra = '''      // PROJECT4_API_STATUS_PROBE: invalid-descriptor checks only.
      {
         uint8_t byteValue = 0;
         uint16_t badRead = call Transport.read(0, &byteValue, 1);
         uint8_t readStatus = call Transport.status(0);
         uint16_t badWrite = call Transport.write(MAX_NUM_OF_SOCKETS + 1, &byteValue, 1);
         uint8_t writeStatus = call Transport.status(MAX_NUM_OF_SOCKETS + 1);
         error_t badClose = call Transport.close(0);
         dbg("Project4Sockets",
             "t=%lu node=%u API_INVALID read_fd=0 read=%u read_status=%u write_fd=%u write=%u write_status=%u close=%s\\n",
             (unsigned long)call testTimer.getNow(), TOS_NODE_ID,
             badRead, readStatus, MAX_NUM_OF_SOCKETS + 1,
             badWrite, writeStatus,
             badClose == FAIL ? "FAIL" : "UNEXPECTED_SUCCESS");
      }'''
    accept_anchor = '''         memset(&streamConnections[connection], 0,
                  sizeof(StreamConnection));'''
    accept_extra = '''         // PROJECT4_API_STATUS_PROBE: reset when an accepted fd is reused.
         apiLoggedWouldBlock[connection] = FALSE;
         apiLoggedEof[connection] = FALSE;'''
    read_anchor = '''                  n = call Transport.read(
                     fd, stream->pending, sizeof(stream->pending));'''
    read_extra = '''                  // PROJECT4_API_STATUS_PROBE: zero count is not sufficient;
                  // status distinguishes empty/open from EOF after peer FIN.
                  if (n == 0 && call Transport.status(fd) == SOCKET_WOULD_BLOCK &&
                      !apiLoggedWouldBlock[fd]) {
                     apiLoggedWouldBlock[fd] = TRUE;
                     dbg("Project4Sockets",
                         "t=%lu node=%u fd=%u API_READ_WOULD_BLOCK status=%u\\n",
                         (unsigned long)call testTimer.getNow(), TOS_NODE_ID,
                         fd, call Transport.status(fd));
                  }
                  if (n == 0 && call Transport.status(fd) == SOCKET_EOF &&
                      !apiLoggedEof[fd]) {
                     apiLoggedEof[fd] = TRUE;
                     dbg("Project4Sockets",
                         "t=%lu node=%u fd=%u API_READ_EOF status=%u\\n",
                         (unsigned long)call testTimer.getNow(), TOS_NODE_ID,
                         fd, call Transport.status(fd));
                  }'''

    for anchor, extra in [(global_anchor, extra_globals),
                          (boot_anchor, boot_extra),
                          (accept_anchor, accept_extra),
                          (read_anchor, read_extra)]:
        if src.count(anchor) != 1:
            raise RuntimeError('Expected exactly one anchor (found %d): %s' %
                               (src.count(anchor), anchor[:70]))
        src = src.replace(anchor, anchor + '\n' + extra, 1)

    shutil.copy2(SOURCE, BACKUP)
    with open(SOURCE, 'w') as f:
        f.write(src)
    print('Installed temporary API probe into Node.nc')
    print('Backup: ' + BACKUP)
    print('Next: make micaz sim')


def restore():
    if not os.path.exists(BACKUP):
        raise RuntimeError('Backup not found: ' + BACKUP)
    if not os.path.exists(SOURCE):
        raise RuntimeError('Node.nc is missing')
    with open(SOURCE, 'r') as f:
        src = f.read()
    if MARKER not in src:
        raise RuntimeError('Current Node.nc does not contain probe; refusing to overwrite')
    shutil.copy2(BACKUP, SOURCE)
    os.remove(BACKUP)
    print('Original Node.nc restored. Rebuild with: make micaz sim')


def check(ok, description):
    print(('PASS' if ok else 'FAIL') + ' | ' + description)
    return bool(ok)


def test():
    from TestSim import TestSim
    from run import (advance, cmdStreamServer, cmdStreamClient,
                     cmdStreamStart, cmdStreamClose)
    if not os.path.isfile(SOURCE):
        raise RuntimeError('Run from project root')
    with open(SOURCE, 'r') as f:
        if MARKER not in f.read():
            raise RuntimeError('Install the probe and rebuild before running test')

    s = TestSim()
    s.t.randomSeed(160)
    s.loadTopo('project4.topo')
    s.loadNoise('no_noise.txt')
    s.bootAll()
    path = 'project4_api_status.log'
    log = open(path, 'w')
    s.addChannel('Project4Sockets', log)
    s.addChannel('Project4App', log)
    s.addChannel('Project3TGen', log)
    advance(s, 90)
    s.ping(1, 3, 'project4')
    advance(s, 10)
    cmdStreamServer(s, 3, 41)
    advance(s, 2)
    cmdStreamClient(s, 1, 10, 3, 41, 'A')
    advance(s, 15)  # Established and accepted, but no message yet.
    cmdStreamStart(s, 1, 10)
    advance(s, 110)
    cmdStreamClose(s, 1, 10)
    advance(s, 65)  # FIN exchange, EOF observation, bounded cleanup.
    log.flush()
    log.close()

    with open(path, 'r') as f:
        lines = f.read().splitlines()

    def matches(*tokens):
        return [line for line in lines if all(tok in line for tok in tokens)]

    invalid = matches('node=1', 'API_INVALID')
    invalid_ok = bool(invalid and 'read=0 read_status=3' in invalid[0] and
                      'write_fd=4 write=0 write_status=3' in invalid[0] and
                      'close=FAIL' in invalid[0])
    server_accept = matches('node=3', 'ACCEPT listener=1')
    would_block = matches('node=3', 'API_READ_WOULD_BLOCK status=1')
    eof = matches('node=3', 'API_READ_EOF status=2')
    echoed = matches('node=1', 'ECHO_OK tag=A bytes=256 mismatches=0 message=1')
    client_closed = matches('node=1', 'STREAM_CLOSED role=CLIENT tag=A result=OK')
    server_closed = matches('node=3', 'STREAM_CLOSED role=SERVER tag=A result=OK')

    print('\n=== PROJECT 4 SOCKET STATUS ===')
    tests = [
        check(invalid_ok, 'Invalid fd read/write return zero, status INVALID (3), close fails'),
        check(bool(server_accept), 'Server accepted the test connection'),
        check(bool(would_block), 'Empty established socket returns WOULD_BLOCK (1), not EOF'),
        check(bool(echoed), 'Client validates full 256-byte echo'),
        check(bool(eof), 'After peer FIN, drained server read reports EOF (2)'),
        check(bool(client_closed and server_closed), 'Both endpoints closed successfully'),
        check(not bool(matches('ECHO_FAIL')) and not bool(matches('CONNECT_DONE result=FAIL')),
              'No unexpected echo or connection failure'),
    ]
    if would_block and eof and echoed:
        tests.append(check(lines.index(would_block[0]) < lines.index(echoed[0]) < lines.index(eof[0]),
                           'WOULD_BLOCK observed before echo; EOF observed only after echo'))
    else:
        tests.append(check(False, 'Status event ordering'))
    print('RESULT: ' + ('PASS' if all(tests) else 'FAIL'))
    print('Detailed log: ' + path)
    print('Remember to run: python -u demo_project4_socket_status.py restore')
    return 0 if all(tests) else 1


def main():
    if len(sys.argv) != 2 or sys.argv[1] not in ('install', 'test', 'restore'):
        print('Usage: python -u demo_project4_socket_status.py install|test|restore')
        return 2
    action = sys.argv[1]
    if action == 'install':
        install()
    elif action == 'restore':
        restore()
    else:
        return test()
    return 0


if __name__ == '__main__':
    try:
        sys.exit(main())
    except Exception as exc:
        print('ERROR: ' + str(exc))
        sys.exit(1)
