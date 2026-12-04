# CSE 160 Project 4 -- remaining concurrent-socket demonstrations.
# Place this file in the CSE160-Project1 directory beside run.py and TestSim.py.
# Run inside the course TinyOS Docker image AFTER: make micaz sim
#
#   python -u demo_project4_remaining.py b
#   python -u demo_project4_remaining.py c
#   python -u demo_project4_remaining.py c_pause
#
# The script writes a separate log and prints PASS/FAIL checks.
# Python 2.7 / 3 compatible source syntax (TestSim.py itself uses Python 2).
from __future__ import print_function

import re
import sys
from TestSim import TestSim
from run import (advance, cmdStreamServer, cmdStreamClient,
                 cmdStreamStart, cmdStreamClose,
                 cmdStreamPause, cmdStreamResume)


def collect_lines(log_path):
    with open(log_path, 'r') as source:
        return source.read().splitlines()


def log_time(line):
    match = re.search(r'\bt=(\d+)\b', line)
    return int(match.group(1)) if match else -1


def find(lines, *terms):
    return [line for line in lines if all(term in line for term in terms)]


def check(condition, description):
    print(('PASS' if condition else 'FAIL') + ' | ' + description)
    return condition


def scenario_b(s):
    # B: node 1 uses different local ports to connect to two servers.
    # 1:10 -> 3:41 and 1:11 -> 4:41 (both routes via node 2).
    cmdStreamServer(s, 3, 41)
    advance(s, 1)
    cmdStreamServer(s, 4, 41)
    advance(s, 2)
    cmdStreamClient(s, 1, 10, 3, 41, 'A')
    advance(s, 4)
    cmdStreamClient(s, 1, 11, 4, 41, 'B')
    advance(s, 9)
    # Both must be established before either START.
    cmdStreamStart(s, 1, 10)
    advance(s, 1)
    cmdStreamStart(s, 1, 11)
    advance(s, 150)
    cmdStreamClose(s, 1, 10)
    advance(s, 1)
    cmdStreamClose(s, 1, 11)
    advance(s, 55)


def scenario_c(s, pause_reads):
    # C: two client nodes reuse local port 10, connecting to one listener.
    # 1:10 -> 3:41 and 4:10 -> 3:41.
    cmdStreamServer(s, 3, 41)
    advance(s, 2)
    cmdStreamClient(s, 1, 10, 3, 41, 'A')
    advance(s, 4)
    cmdStreamClient(s, 4, 10, 3, 41, 'B')
    advance(s, 10)

    # With the server listener allocated first, A accepted second, B third,
    # node 3 should have listener fd=1, A fd=2, and B fd=3.
    # Confirm the ACCEPT log entries before relying on fd=2.
    if pause_reads:
        cmdStreamPause(s, 3, 2)
        advance(s, 1)

    # Run both streams concurrently; A should fill its 128-byte receive
    # buffer while B continues to a complete 256-byte verified echo.
    cmdStreamStart(s, 1, 10)
    advance(s, 1)
    cmdStreamStart(s, 4, 10)
    if pause_reads:
        advance(s, 75)
        cmdStreamResume(s, 3, 2)
    advance(s, 140)
    cmdStreamClose(s, 1, 10)
    advance(s, 1)
    cmdStreamClose(s, 4, 10)
    advance(s, 55)


def verify(lines, which):
    if which == 'b':
        client_a, client_b = 'node=1', 'node=1'
        server_a, server_b = 'node=3', 'node=4'
    else:
        client_a, client_b = 'node=1', 'node=4'
        server_a = server_b = 'node=3'

    connect_a = find(lines, client_a, 'CONNECT_DONE result=OK tag=A')
    connect_b = find(lines, client_b, 'CONNECT_DONE result=OK tag=B')
    echo_a = find(lines, client_a, 'ECHO_OK tag=A bytes=256 mismatches=0 message=1')
    echo_b = find(lines, client_b, 'ECHO_OK tag=B bytes=256 mismatches=0 message=1')
    accepted_a = find(lines, server_a, 'fd=2 ACCEPT listener=1')
    accepted_b = find(lines, server_b,
                      'fd=3 ACCEPT listener=1' if which != 'b'
                      else 'fd=2 ACCEPT listener=1')
    closed_a_client = find(lines, client_a, 'STREAM_CLOSED role=CLIENT tag=A result=OK')
    closed_b_client = find(lines, client_b, 'STREAM_CLOSED role=CLIENT tag=B result=OK')
    closed_a_server = find(lines, server_a, 'STREAM_CLOSED role=SERVER tag=A result=OK')
    closed_b_server = find(lines, server_b, 'STREAM_CLOSED role=SERVER tag=B result=OK')

    results = []
    results.append(check(bool(connect_a and connect_b), 'Both connections established'))
    results.append(check(bool(accepted_a and accepted_b), 'Server(s) accepted both connections'))
    results.append(check(bool(echo_a and echo_b), 'Both clients verified exactly 256 echoed bytes'))
    results.append(check(bool(closed_a_client and closed_b_client and
                              closed_a_server and closed_b_server),
                         'Both clients and both server sockets closed successfully'))

    # Verify interleaving, not just that both sockets were opened.
    starts = find(lines, 'STREAM_START tag=')
    first_echo_time = min([log_time(x) for x in echo_a + echo_b] or [0])
    results.append(check(len(starts) >= 2 and
                         all(log_time(x) < first_echo_time for x in starts[:2]),
                         'Both streams started before either completed'))
    if which != 'c_pause':
        reads_a = find(lines, server_a, 'SERVER_READ tag=A')
        reads_b = find(lines, server_b, 'SERVER_READ tag=B')
        results.append(check(bool(reads_a and reads_b and
                                  log_time(reads_a[0]) < first_echo_time and
                                  log_time(reads_b[0]) < first_echo_time),
                             'Both servers read stream data before the first echo completed'))

    if which == 'c_pause':
        pause = find(lines, 'node=3', 'fd=2 SERVER_PAUSE')
        resume = find(lines, 'node=3', 'fd=2 SERVER_RESUME')
        zero_window = [x for x in lines if 'node=3' in x and 'wnd=0' in x]
        results.append(check(bool(pause and resume and zero_window and
                                  log_time(pause[0]) < log_time(zero_window[0]) < log_time(resume[0])),
                             'Paused connection advertised zero window before resume'))
        results.append(check(bool(pause and resume and echo_b and
                                  log_time(pause[0]) < log_time(echo_b[0]) < log_time(resume[0])),
                             'B completed its full echo while A was paused'))
        results.append(check(bool(resume and echo_a and
                                  log_time(resume[0]) < log_time(echo_a[0])),
                             'A completed its echo after reads resumed'))
        probes = find(lines, 'WINDOW_CHECK_TX peerWnd=0')
        print('Zero-window probes observed: ' + str(len(probes)))

    unexpected = [line for line in lines if
                  ('CONNECT_DONE result=FAIL' in line or
                   'STREAM_CLOSED role=CLIENT' in line and 'result=FAIL' in line or
                   'ECHO_FAIL' in line)]
    results.append(check(not unexpected, 'No failed stream or echo in this scenario'))
    for line in unexpected[:5]:
        print('  ' + line)

    return all(results)


def main():
    if len(sys.argv) != 2 or sys.argv[1] not in ('b', 'c', 'c_pause'):
        print('Usage: python -u demo_project4_remaining.py b|c|c_pause')
        return 2
    which = sys.argv[1]
    log_path = 'project4_scenario_%s.log' % which

    s = TestSim()
    s.t.randomSeed(160)
    s.loadTopo('project4.topo')
    s.loadNoise('no_noise.txt')
    s.bootAll()

    log = open(log_path, 'w')
    s.addChannel('Project4Sockets', log)
    s.addChannel('Project4App', log)
    s.addChannel('Project3TGen', log)

    # Converge DV on the four-node, two-hop topology before socket setup.
    advance(s, 90)
    # Verify the route with a ping from each participating client node.
    s.ping(1, 3, 'project4')
    advance(s, 1)
    if which == 'b':
        s.ping(1, 4, 'project4')
    else:
        s.ping(4, 3, 'project4')
    advance(s, 10)

    if which == 'b':
        scenario_b(s)
    else:
        scenario_c(s, which == 'c_pause')

    log.flush()
    log.close()
    lines = collect_lines(log_path)
    print('\n=== PROJECT 4 %s ===' % which.upper())
    passed = verify(lines, which)
    print('RESULT: ' + ('PASS' if passed else 'FAIL'))
    print('Detailed log: ' + log_path)
    return 0 if passed else 1


if __name__ == '__main__':
    sys.exit(main())
