# CSE 160 - Project 4: Stream Sockets and Concurrent Connections

## Overview

For Project 4, I extended my Project 3 reliable transport implementation by adding a stream socket interface and a simple text echo application. The goal was to allow multiple clients to communicate with servers at the same time while keeping their connections independent.

This project builds on Neighbor Discovery, Distance Vector routing, IP forwarding, and reliable transport from the previous projects.

## Implementation

The main implementation is in `TransportP.nc`, with the echo application and test commands handled in `Node.nc`.

The socket interface supports the following operations:

- `socket()` - Creates a new socket.
- `bind()` - Assigns a local address and port.
- `listen()` / `listenBacklog()` - Starts listening for connections.
- `accept()` - Accepts an established connection.
- `connect()` - Starts a connection using the three-way handshake.
- `write()` - Adds data to the send buffer.
- `read()` - Reads available data from the receive buffer.
- `close()` - Closes a connection using FIN and ACK.
- `status()` - Checks the result of a socket operation.
- `release()` - Releases a closed socket record.

Each node supports up to 3 socket records. The server uses one socket for listening and separate sockets for accepted connections. I used an `acceptedPending` flag to track connections waiting to be accepted.

Each connection is identified using its local and remote node addresses and ports.

## Buffers and Data Transfer

Each connected socket uses:

- 128-byte send buffer
- 128-byte receive buffer
- 33-byte maximum outstanding send window
- 9-byte transport header
- Up to 11 application data bytes per packet

Each client sends a 256-byte message containing a connection tag, lowercase letters, and a newline at the end.

The client writes up to 16 bytes at a time and reads the echo in chunks of up to 7 bytes. Partial writes are handled by tracking how many bytes were accepted and retrying the remaining data.

The server reads incoming data and echoes it back through the same connection.

## Running the Project

The project uses TinyOS and TOSSIM inside the course Docker environment.

From the project directory, compile using:

# Build inside the TinyOS Docker container
make micaz sim

# Project 3
python -u run.py clean 25
python -u run.py loss 25
python -u run.py zero-window 145

# Project 4: Scenario A and close isolation
python -u demo_close_isolation.py

# Project 4: Scenarios B and C
python -u demo_project4_remaining.py b
python -u demo_project4_remaining.py c

# Project 4: Pause/resume
python -u demo_project4_remaining.py c_pause

# Project 4: Socket API checks
python -u demo_project4_api_edges.py bind
python -u demo_project4_api_edges.py capacity

The additional `demo_project4_socket_status.py` script tests invalid descriptors, WOULD_BLOCK, and EOF using temporary diagnostic logging.

## Test Results

All three required connection scenarios completed successfully. Each client received its full 256-byte echo with zero mismatches, and the connections closed successfully.

Additional results:

- Partial writes were handled without losing or repeating data.
- One paused connection did not prevent another connection from finishing.
- The zero-window test observed 25 window probes before the paused connection resumed.
- Closing one connection did not interrupt another active connection.
- A remaining connection successfully exchanged a second 32-byte message.
- Duplicate port bindings were rejected.
- A fourth socket allocation was rejected when all three slots were occupied.
- Invalid descriptors, WOULD_BLOCK, and EOF were handled correctly.
- Existing connections continued working after the listening socket closed.

## Project Files

- `Node.nc` - Main application, socket testing, and echo handling.
- `NodeC.nc` - Connects the application to its components.
- `lib/modules/TransportP.nc` - Reliable transport and socket implementation.
- `lib/interfaces/Transport.nc` - Socket interface declarations.
- `includes/socket.h` - Socket definitions and states.
- `includes/transport_packet.h` - Transport packet definitions.
- `lib/modules/DVP.nc` - Distance Vector routing.
- `lib/modules/IPP.nc` - IP forwarding.
- `run.py` - Simulator command functions.
- `TestSim.py` - TOSSIM simulation setup.
- `demo_*.py` - Project 4 demonstration and testing scripts.

The `includes/`, `lib/`, `topo/`, and `noise/` folders contain the supporting files needed to build and run the project.

## Documentation

- `CSE160Proj4Summary.pdf` - One-page implementation design.
- `CSE160Proj4Disc.pdf` - Answers to the four discussion questions.

## Conclusion

Project 4 successfully extends the reliable transport protocol from Project 3 with a socket interface that supports multiple concurrent connections. The tests showed that each connection can send, receive, and close independently while using the existing routing, retransmission, and flow-control mechanisms.