# Project 4 required close-isolation demonstration.
# Python 3.4 compatible; assumes add_second_message.py has been applied to Node.nc.
# Usage: python -u demo_close_isolation.py > close_isolation.log 2>&1
from __future__ import print_function
from TestSim import TestSim
from run import advance, cmdStreamServer, cmdStreamClient, cmdStreamStart, cmdStreamClose

s = TestSim()
s.t.randomSeed(160)
s.loadTopo('project4.topo')
s.loadNoise('no_noise.txt')
s.bootAll()
s.addChannel('Project4Sockets')
s.addChannel('Project4App')
s.addChannel('Project3TGen')
s.addChannel('routing')

advance(s, 90)
cmdStreamServer(s, 3, 41)
advance(s, 2)
cmdStreamClient(s, 1, 10, 3, 41, 'A')
advance(s, 3)
cmdStreamClient(s, 1, 11, 3, 41, 'B')
advance(s, 7)

print('--- STARTING TWO 256-BYTE LINES ---')
cmdStreamStart(s, 1, 10)
advance(s, 1)
cmdStreamStart(s, 1, 11)
advance(s, 180)

print('--- CLOSING A, KEEPING B OPEN ---')
cmdStreamClose(s, 1, 10)
advance(s, 45)

print('--- SENDING SECOND 32-BYTE LINE ON B ---')
cmdStreamStart(s, 1, 11)
advance(s, 100)

print('--- CLOSING B ---')
cmdStreamClose(s, 1, 11)
advance(s, 50)
print('--- CLOSE ISOLATION DEMO COMPLETE ---')
