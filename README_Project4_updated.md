# CSE 160 — Project 4: Stream Sockets and Concurrent Connections

## Overview

This project extends the Project 3 reliable transport implementation over the Project 2 distance-vector (DV) routing/IP forwarding stack. The application uses `Transport` socket commands for two-way newline-terminated text echo. Transport handles the SYN/SYN-ACK/ACK handshake, byte-sequence acknowledgments, retransmission, the sender/receiver sliding windows, and FIN-based close. The application keeps independent state for every active descriptor.

The working repository is still called `CSE160-Project1`, but contains Projects 1–4 cumulatively.

## Implementation and socket interface

The interface is `lib/interfaces/Transport.nc`; constants and socket records are in `includes/socket.h`; implementation is `lib/modules/TransportP.nc`; the application is `Node.nc`.

```c
socket_t socket();
error_t bind(socket_t fd, socket_addr_t *addr);
error_t listen(socket_t fd);
error_t listenBacklog(socket_t fd, uint8_t maxPending);
socket_t accept(socket_t listenFd);
error_t connect(socket_t fd, socket_addr_t *remote);
uint16_t write(socket_t fd, uint8_t *buff, uint16_t length);
uint16_t read(socket_t fd, uint8_t *buff, uint16_t capacity);
uint8_t status(socket_t fd);
error_t close(socket_t fd);
error_t release(socket_t fd);
```

- Descriptors are **local**, numbered `1..3`; `0` represents no descriptor. A fourth allocation fails safely if all three records are used.
- A listener remains separate from the descriptors returned by `accept()`. The echo listener uses `listenBacklog(fd, 2)`. One server can keep listener `fd=1` and accepted sockets `fd=2`/`fd=3` active simultaneously.
- `TransportP.nc` uses **table-scanning acceptance bookkeeping**, not a separate FIFO queue. An established, unaccepted connection is marked `acceptedPending`; `accept()` returns it once and clears that flag. Handshaking connections also count toward bounded pending capacity.
- Incoming transport traffic is mapped to a connection using the local and remote **node address and port** tuple. Two accepted sockets may share server port 41; two clients on different nodes may both use source port 10.
- A duplicate explicit `bind()` to an already occupied local port fails. A successful `connect()` call only **starts** setup; `connectDone()` reports asynchronous success or failure. `closed()` reports completion of teardown.
- `write()` copies a bounded number of bytes into transport-owned send storage and returns that **accepted count**, not an indication of peer delivery. The client advances its stream offset only by the returned count. `read()` consumes the available ordered prefix and returns its byte count.
- A zero-byte `read()` or `write()` must be interpreted with `status(fd)`, because no progress, EOF, and errors are distinct cases. Relevant codes: `SOCKET_OK=0`, `SOCKET_WOULD_BLOCK=1`, `SOCKET_EOF=2`, `SOCKET_INVALID=3`, `SOCKET_BAD_STATE=4`, `SOCKET_BAD_ARGUMENT=5`, and `SOCKET_FAILED=6`. Invalid `close()` returns `FAIL`. Explicit bind conflicts return `FAIL`, rather than exposing a distinct address-in-use status to the caller.
- Closing a listener stops new accepts without closing existing accepted sockets. Closing a connected descriptor drains already accepted outgoing bytes before the FIN exchange. Received buffered bytes are not treated as EOF until the peer FIN is received and the buffer is drained.

### Capacities, protocol, and timers

| Parameter | Implementation |
|---|---|
| Descriptors / socket records | `MAX_NUM_OF_SOCKETS=3` per node |
| Pending listener backlog | `2` for the echo server, subject to free records |
| Send and receive storage | 128 bytes of each per connected socket record |
| Sender outstanding window | 33 bytes per connection |
| Transport header | 9 encoded bytes (`includes/transport_packet.h`) |
| Maximum application bytes per data segment | 11 bytes (`20` network payload bytes minus `9` transport bytes) |
| Transport timer interval | 100 ms simulated |
| Retransmission timeout | 3000 ms simulated; at most 5 retries |
| Stall limit | 60000 ms simulated |
| Zero-window check interval | 3000 ms simulated |
| TIME_WAIT retention | 20000 ms simulated |

The 29-byte course packet budget includes the 8-byte network header and 9-byte transport header, leaving **11 data bytes per segment**. The 256-byte application message therefore needs at least 24 data segments in each direction, exceeding a single 128-byte receive buffer. The Project 3 README documents the supported no-wrap sequence-number convention.

## Echo application and byte-stream handling

`Node.nc` generates one **256-byte**, newline-terminated message per client with `streamByte(tag, offset, length)`:

- Byte 0: the one-character connection tag (e.g., `A` or `B`).
- Bytes 1–254: cyclic lowercase ASCII letters `a..z` determined by `(offset-1)%26`.
- Byte 255: newline (`\n`, ASCII 10). No transmitted NUL terminator.

A subsequent message on the same established connection, if explicitly started after completion of the first, is **32 bytes** including the final newline. Every descriptor has separate message offsets and echo-verification counters.

The client requests up to **31 bytes** per `write()` and reads up to **7 bytes** per timer pass; partial writes are retried using only the unwritten suffix. The server reads at most **16 bytes** at a time, prints with descriptor/connection tags, and retains an unaccepted echo suffix in its own 16-byte pending buffer. A server does not read over its pending echo data. A newline marks a message boundary even if the message spans multiple reads. The client compares each returned byte and checks the exact total count; `ECHO_OK ... mismatches=0` is required for success.

The application's periodic service iterates boundedly over the active descriptors. One paused, full, failed, or closing connection does not prevent other sockets, routing advertisements, or timers from running.

## Topology and simulation setup

The input `topo/project4.topo` contains bidirectional links `1–2`, `2–3`, and `2–4`, each at `-54.0`. Node 2 forwards every client–server path. The stable-link tests use `noise/no_noise.txt`, random seed 160, and **90 simulated seconds** of DV convergence before socket setup. The logging channels used are `Project4Sockets`, `Project4App`, and `Project3TGen`.

From the project root inside the course TinyOS Docker container:

```bash
make micaz sim
```

Available test-driver commands in `run.py`:

```python
cmdStreamServer(s, node, port)
cmdStreamClient(s, clientNode, localPort, serverNode, serverPort, tag)
cmdStreamStart(s, node, localPort)
cmdStreamClose(s, node, localPort)
cmdStreamPause(s, node, serverFd)
cmdStreamResume(s, node, serverFd)
```

### Required simultaneous-connection configurations

| Scenario | Connection 1 | Connection 2 | Verification |
|---|---|---|---|
| A — one client, one server | Node 1:10 → Node 3:41 | Node 1:11 → Node 3:41 | One listener accepts two distinct sockets |
| B — one client, two servers | Node 1:10 → Node 3:41 | Node 1:11 → Node 4:41 | Remote-endpoint identity |
| C — two clients, one server | Node 1:10 → Node 3:41 | Node 4:10 → Node 3:41 | Different client nodes reuse local port 10 |

The baseline Scenario A plus close-isolation test is in `demo_close_isolation.py`. Scenarios B, C, and C with one paused server consumer use `demo_project4_remaining.py`. The API edge-case tests use `demo_project4_api_edges.py`. These last two scripts must be **added to the repository/submission** if tests are to be reproduced from this README; they were provided separately from the original ZIP.

```bash
# Scenario A, including a second 32-byte message on the surviving connection
python -u demo_close_isolation.py > close_isolation.log 2>&1

# Scenario B and C (these scripts write their own detailed logs)
python -u demo_project4_remaining.py b
python -u demo_project4_remaining.py c
python -u demo_project4_remaining.py c_pause

# Socket bind and allocation-capacity checks
python -u demo_project4_api_edges.py bind
python -u demo_project4_api_edges.py capacity
```

For the paused scenario, Node 3's accepted fd=2 is paused while connection B continues. Verify acceptance order before reusing a specific fd in a modified schedule. The pause fills A's receive buffer and produces `wnd=0`; after the B echo completes, reads resume on A, which then also completes.

### Temporary status probe

`demo_project4_socket_status.py` is a **reversible diagnostic**, not a permanent source modification. It injects test-only logs into `Node.nc`, builds and tests invalid-fd calls and read statuses, then restores the original `Node.nc` from its backup. Rebuild after restoration to return to the submitted code.

```bash
python -u demo_project4_socket_status.py install
make micaz sim
python -u demo_project4_socket_status.py test
python -u demo_project4_socket_status.py restore
make micaz sim
```

Do **not** submit an instrumented `Node.nc` or leftover backup as though they were the production implementation.

## Validation results

The following outcomes combine the earlier repository logs with newer terminal test summaries from the continued Project 4 validation. The newer detailed logs were created **inside Docker** and should be copied into the final submission if full evidence is required; they were not in the original uploaded repository ZIP.

| Test | Outcome |
|---|---|
| Scenario A / close isolation (`close_isolation.log`) | PASS: both 256-byte echoes; A closed while B stayed open; B's second 32-byte echo correct (`message=2`, `mismatches=0`); B closed successfully |
| Scenario B (`project4_scenario_b.log`) | PASS: both connections established and accepted, interleaved transfer, both 256-byte echoes correct, graceful close on all four endpoints |
| Scenario C (`project4_scenario_c.log`) | PASS: both nodes could use local port 10; interleaved transfers, correct 256-byte echoes, graceful close |
| Scenario C, paused A (`project4_scenario_c_pause.log`) | PASS: zero receive window on paused A; B finished while A was paused; A finished after resume; 25 zero-window probes; both closed successfully |
| Partial write (`partial_write_test.log`) | PASS: partial-write handling and exact 256-byte echoes with zero mismatches |
| Listener close (`project4_listener_close_test.log`) | PASS: listener on Node 3 port 41 closed, A and B still received full correct echoes and later closed; a new Node 4 connection to port 41 failed after retry limit |
| Duplicate bind (`project4_api_bind.log`) | PASS: duplicate server/client port binds rejected; A and B still established, echoed 256 bytes, and closed |
| Socket capacity (`project4_api_capacity.log`) | PASS: three client sockets connected; fourth allocation rejected; existing A transferred and closed successfully |
| Socket status (`project4_api_status.log`) | PASS: invalid fd read/write returned 0 with `SOCKET_INVALID=3` and close failed; empty established read was `SOCKET_WOULD_BLOCK=1`; drained socket after FIN was `SOCKET_EOF=2`; normal echo and both closes succeeded |
| Earlier transport regression/loss tests | Previously passed Project 3 transfer, loss recovery, and zero-window cases (see `README_Project3.md`) |

The socket-status probe was restored successfully (`Original Node.nc restored`). The user's last terminal excerpt begins `make micaz sim` after restoration but does **not** show the final compile-success line, so verify the rebuilt production version before final submission.

Recommended final summary extraction (replace file names as needed):

```bash
grep -E 'CONNECT_DONE|ACCEPT listener|PARTIAL_WRITE|SERVER_READ|ECHO_OK|STREAM_CLOSED|SERVER_PAUSE|SERVER_RESUME|WINDOW_CHECK_TX|FAIL' project4_scenario_c_pause.log | tail -n 80
```

## Source and deliverables checklist

Key implementation files: `Node.nc`, `NodeC.nc`, `includes/socket.h`, `includes/transport_packet.h`, `includes/command.h`, `lib/interfaces/Transport.nc`, `lib/modules/TransportP.nc`, `lib/modules/IPP.nc`, `lib/modules/DVP.nc`, `lib/modules/SimpleSendP.nc`, `lib/modules/CommandHandlerP.nc`, and cumulative Project 1/2 sources. Include `Makefile`, `TestSim.py`, `run.py`, their support files, `topo/project4.topo`, `noise/no_noise.txt`, and reproducible demo scripts.

Before uploading the final ZIP:

1. Confirm the **restored, uninstrumented** source builds (`make micaz sim`).
2. Copy the two new driver scripts (`demo_project4_remaining.py`, `demo_project4_api_edges.py`) into the project root and optionally include the reversible status probe script for reproducibility.
3. Copy the latest Docker-generated logs or concise results into the submission (at minimum retain the results and commands shown above).
4. Include this Project 4 README as `README_Project4.md`.
5. Prepare the required **one-page design PDF** and **four concise discussion answers** as a PDF (separate or combined).
6. Package only required source/supporting files, excluding `.git`, temporary backup files, generated simulator binaries, and other scratch artifacts unless required by the instructor.

## Known interface limitation

This implementation distinguishes `WOULD_BLOCK`, `EOF`, and `INVALID` through `status(fd)` after count-returning reads/writes. However, explicit `bind()` conflicts return TinyOS `FAIL` without a separately queryable `SOCKET_ADDR_IN_USE` code in the demonstrated path. This should be stated accurately if the TA asks about error granularity.
