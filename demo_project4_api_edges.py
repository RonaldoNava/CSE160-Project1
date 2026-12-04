# CSE 160 Project 4 - socket API edge-case demonstrations.
# Run after: make micaz sim
#   python -u demo_project4_api_edges.py bind
#   python -u demo_project4_api_edges.py capacity
# Uses existing run.py and Node.nc commands; no nesC changes needed.
from __future__ import print_function
import sys
from TestSim import TestSim
from run import (advance, cmdStreamServer, cmdStreamClient,
                 cmdStreamStart, cmdStreamClose)


def check(ok, description):
    print(('PASS' if ok else 'FAIL') + ' | ' + description)
    return bool(ok)


def lines_matching(lines, *parts):
    return [line for line in lines if all(part in line for part in parts)]


def setup(scenario):
    s = TestSim()
    s.t.randomSeed(160)
    s.loadTopo('project4.topo')
    s.loadNoise('no_noise.txt')
    s.bootAll()
    log_path = 'project4_api_%s.log' % scenario
    output = open(log_path, 'w')
    s.addChannel('Project4Sockets', output)
    s.addChannel('Project4App', output)
    s.addChannel('Project3TGen', output)
    advance(s, 90)  # Let DV converge before socket setup.
    s.ping(1, 3, 'project4')
    advance(s, 1)
    s.ping(1, 4, 'project4')
    advance(s, 10)
    return s, output, log_path


def run_bind(s):
    # Duplicate listener bind on node 3 should fail, preserving fd=1.
    cmdStreamServer(s, 3, 41)
    advance(s, 2)
    cmdStreamServer(s, 3, 41)
    advance(s, 2)

    # Duplicate explicit client local-port bind on node 1 should fail.
    cmdStreamClient(s, 1, 10, 3, 41, 'A')
    advance(s, 9)
    cmdStreamClient(s, 1, 10, 3, 41, 'X')
    advance(s, 2)

    # The failed bind must not damage A or prevent a distinct port 11.
    cmdStreamClient(s, 1, 11, 3, 41, 'B')
    advance(s, 11)
    cmdStreamStart(s, 1, 10)
    advance(s, 1)
    cmdStreamStart(s, 1, 11)
    advance(s, 155)
    cmdStreamClose(s, 1, 10)
    advance(s, 1)
    cmdStreamClose(s, 1, 11)
    advance(s, 65)


def verify_bind(lines):
    tests = []
    tests.append(check(bool(lines_matching(lines, 'node=3', 'SERVER_FAIL port=41')),
                       'Second listener bind to occupied port 41 rejected'))
    tests.append(check(bool(lines_matching(lines, 'node=1', 'CLIENT_FAIL bind/connect')),
                       'Second explicit client bind to port 10 rejected'))
    for tag in ('A', 'B'):
        tests.append(check(bool(lines_matching(lines, 'node=1',
                         'CONNECT_DONE result=OK tag=' + tag)) and
                           bool(lines_matching(lines, 'node=1',
                         'ECHO_OK tag=%s bytes=256 mismatches=0 message=1' % tag)),
                           'Client %s still establishes and validates 256-byte echo' % tag))
        tests.append(check(bool(lines_matching(lines, 'node=1',
                         'STREAM_CLOSED role=CLIENT tag=%s result=OK' % tag)) and
                           bool(lines_matching(lines, 'node=3',
                         'STREAM_CLOSED role=SERVER tag=%s result=OK' % tag)),
                           'Client and server %s close successfully' % tag))
    tests.append(check(not bool(lines_matching(lines, 'ECHO_FAIL')),
                       'No echo validation failures'))
    return all(tests)


def run_capacity(s):
    # Node 1 has MAX_NUM_OF_SOCKETS=3. Allocate three valid client sockets.
    cmdStreamServer(s, 3, 41)
    advance(s, 1)
    cmdStreamServer(s, 4, 41)
    advance(s, 2)
    cmdStreamClient(s, 1, 10, 3, 41, 'A')
    advance(s, 5)
    cmdStreamClient(s, 1, 11, 3, 41, 'B')
    advance(s, 5)
    cmdStreamClient(s, 1, 12, 4, 41, 'C')
    advance(s, 10)

    # The fourth allocation must be refused; don't replace A, B, or C.
    cmdStreamClient(s, 1, 13, 4, 41, 'X')
    advance(s, 2)
    # Confirm one existing connection remains usable after refusal.
    cmdStreamStart(s, 1, 10)
    advance(s, 110)
    cmdStreamClose(s, 1, 10)
    advance(s, 65)


def verify_capacity(lines):
    tests = []
    for tag in ('A', 'B', 'C'):
        tests.append(check(bool(lines_matching(lines, 'node=1',
                         'CONNECT_DONE result=OK tag=' + tag)),
                           'Client %s established before table exhaustion' % tag))
    tests.append(check(bool(lines_matching(lines, 'node=1', 'CLIENT_FAIL no sockets')),
                       'Fourth client allocation rejected when all three slots occupied'))
    tests.append(check(bool(lines_matching(lines, 'node=1',
                       'ECHO_OK tag=A bytes=256 mismatches=0 message=1')),
                       'Original client A still transfers correctly after rejected allocation'))
    tests.append(check(bool(lines_matching(lines, 'node=1',
                       'STREAM_CLOSED role=CLIENT tag=A result=OK')) and
                       bool(lines_matching(lines, 'node=3',
                       'STREAM_CLOSED role=SERVER tag=A result=OK')),
                       'Original client A closes cleanly after table exhaustion'))
    tests.append(check(not bool(lines_matching(lines, 'CONNECT_DONE result=FAIL')),
                       'No established client reports unexpected connection failure'))
    return all(tests)


def main():
    if len(sys.argv) != 2 or sys.argv[1] not in ('bind', 'capacity'):
        print('Usage: python -u demo_project4_api_edges.py bind|capacity')
        return 2
    scenario = sys.argv[1]
    s, output, path = setup(scenario)
    if scenario == 'bind':
        run_bind(s)
    else:
        run_capacity(s)
    output.flush()
    output.close()
    with open(path, 'r') as handle:
        lines = handle.read().splitlines()
    print('\n=== PROJECT 4 API %s ===' % scenario.upper())
    passed = verify_bind(lines) if scenario == 'bind' else verify_capacity(lines)
    print('RESULT: ' + ('PASS' if passed else 'FAIL'))
    print('Detailed log: ' + path)
    return 0 if passed else 1


if __name__ == '__main__':
    sys.exit(main())
