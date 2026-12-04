#include <string.h>
#include "../../includes/socket.h"
#include "../../includes/transport_packet.h"
#include <Timer.h>

module TransportP {
    provides interface Transport;

    uses interface IP;
    uses interface Timer<TMilli> as transportTimer;
    uses interface Random;    
}

implementation {
// #region Structs and Variables
    void enterTimeWait(socket_store_t *s);

    typedef struct {
        uint8_t srcPort, destPort, flags;

        uint16_t seq, ack;

        uint8_t window, length;

        uint8_t data[TP_MAX_DATA_SIZE];
    }TransportSegment;

    socket_store_t sockets[MAX_NUM_OF_SOCKETS];

    bool testDropNextData = FALSE;

// #endregion

// #region Packet Encoding and Decoding
    // store a 16-bit number as two bytes in network byte order
    void encode16(uint8_t *output, uint16_t value){
        output[0] = (uint8_t)(value >> 8);
        output[1] = (uint8_t)(value & 0xFF);
    }
    // rebuild a 16-bit number from its high and low bytes
    uint16_t decode16(uint8_t high, uint8_t low){
        return ((uint16_t)high << 8) | low;
    }
    // check that a transport segment has valid ports, flags, data length, and receive window
    bool validSegment(TransportSegment *segment){
        if (segment->srcPort == 0 || segment->destPort == 0)
            return FALSE;
        //window must not exceed 128 bytes
        if (segment->window > SOCKET_BUFFER_SIZE)
            return FALSE;
        //dont accept packets who advertise more that 11 bytes of applicattion data
        if (segment->length > TP_MAX_DATA_SIZE)
            return FALSE;

        switch (segment->flags) {
            case TP_FLAG_SYN:
            case TP_FLAG_SYN | TP_FLAG_ACK:
            case TP_FLAG_ACK:
            case TP_FLAG_FIN:
            case TP_FLAG_WINDOW_CHECK:
            return segment->length == 0;

            case TP_FLAG_DATA:
            return segment->length > 0;

            default:
                return FALSE;
        }
    }
    //convert a transport segment into bytes that fit inside the network packet payload
    uint8_t encodeSegment(TransportSegment *segment, uint8_t *payload, uint8_t capacity){
        uint8_t i;

        if (segment == NULL || payload == NULL)
            return 0;

        if (!validSegment(segment))
            return 0;

        if (TP_HEADER_SIZE + segment->length > capacity)
            return 0;

        payload[TP_OFF_SRC_PORT] = segment->srcPort;
        payload[TP_OFF_DST_PORT] = segment->destPort;
        payload[TP_OFF_FLAGS] = segment->flags;

        encode16(&payload[TP_OFF_SEQ], segment->seq);
        encode16(&payload[TP_OFF_ACK], segment->ack);

        payload[TP_OFF_WINDOW] = segment->window;
        payload[TP_OFF_LENGTH] = segment->length;

        for (i = 0; i < segment->length; i++) {
            payload[TP_HEADER_SIZE + i] = segment->data[i];
        }

        return TP_HEADER_SIZE + segment->length;
    }
    //read and validate the transport header and data from a received packet
    bool decodeSegment(uint8_t *payload, uint8_t payloadSize, TransportSegment *segment){
        uint8_t i;

        if (payload == NULL || segment == NULL)
            return FALSE;

        if (payloadSize < TP_HEADER_SIZE || payloadSize > PACKET_MAX_PAYLOAD_SIZE)
            return FALSE;

        segment->srcPort = payload[TP_OFF_SRC_PORT];
        segment->destPort = payload[TP_OFF_DST_PORT];
        segment->flags = payload[TP_OFF_FLAGS];

        segment->seq = decode16(payload[TP_OFF_SEQ], payload[TP_OFF_SEQ + 1]);
        segment->ack = decode16(payload[TP_OFF_ACK], payload[TP_OFF_ACK + 1]);

        segment->window = payload[TP_OFF_WINDOW];
        segment->length = payload[TP_OFF_LENGTH];

        if (!validSegment(segment))
            return FALSE;

        if (TP_HEADER_SIZE + segment->length > payloadSize)
            return FALSE;

        for (i = 0; i < segment->length; i++) {
            segment->data[i] = payload[TP_HEADER_SIZE + i];
        }

        return TRUE;

    }
// #endregion

// #region Socket Lookup and Allocation
    //find an existing connection using all four endpoint values, not just the ports
    int8_t findConnection(uint16_t localAddr, uint8_t localPort,
                          uint16_t remoteAddr, uint8_t remotePort) {
        uint8_t i;

        for (i = 0; i < MAX_NUM_OF_SOCKETS; i++) {
            if (sockets[i].used &&
                sockets[i].state != LISTEN &&
                sockets[i].state != CLOSED &&
                sockets[i].localAddr == localAddr &&
                sockets[i].src == localPort &&
                sockets[i].dest.addr == remoteAddr &&
                sockets[i].dest.port == remotePort) {

                return i;
            }
        }

        return -1;
    }
    //find the listening socket bound to the requested local address and port
    int8_t findListener(uint16_t addr, uint8_t port) {
        uint8_t i;
        for (i=0; i<MAX_NUM_OF_SOCKETS; i++)
            if (sockets[i].used && 
                sockets[i].state == LISTEN && 
                sockets[i].localAddr == addr && 
                sockets[i].src == port){
                
                return i;
            }
               
        return -1;
    }

    //count handshaking and established-but-unaccepted connections for one listener
    uint8_t countPending(int8_t listener) {
        uint8_t i;
        uint8_t count = 0;

        for (i = 0; i < MAX_NUM_OF_SOCKETS; i++) {
            if (i != listener &&
                sockets[i].used &&
                !sockets[i].activeOpen &&
                sockets[i].localAddr == sockets[listener].localAddr &&
                sockets[i].src == sockets[listener].src &&
                (sockets[i].state == SYN_RCVD ||
                (sockets[i].state == ESTABLISHED &&
                sockets[i].acceptedPending))) {

                count++;
            }
        }

        return count;
    }

    //reserve an unused socket record and initialize it for a new descriptor
    int8_t allocateSocket() {
        uint8_t i;

        for (i = 0; i < MAX_NUM_OF_SOCKETS; i++) {
            if (!sockets[i].used) {
                //assign record to 0 before we assign new values
                memset(&sockets[i], 0, sizeof(socket_store_t));

                sockets[i].used = TRUE;
                sockets[i].state = CLOSED;
                sockets[i].localAddr = TOS_NODE_ID;

                return i;
            }
        }

        return -1;
    }
    //convert a 1-based socket descriptor into a valid array index (fd-1)
    int8_t socketIndex(socket_t fd) {
        if(fd == 0 || fd > MAX_NUM_OF_SOCKETS)
            return -1;
        
        if(!sockets[fd-1].used)
            return -1;

        return fd -1;
    }

// #endregion

// #region Timer and Sequence Helpers
    //read the current simulation time from the transport timer
    uint32_t now() {
        return call transportTimer.getNow();
    }
    //check whether a timer deadline has been reached, accounting for timer wraparound
    bool due(uint32_t t, uint32_t deadline) {
        return (int32_t)(t-deadline) >= 0;
    }
    //reset the deadline used to detect a connection that stops making progress
    void progress(socket_store_t *s) {
        s->progressDeadline = now() + TRANSPORT_STALL_MS;
    }
    //set retransmission deadline
    void arm(socket_store_t *s) {
        s->timerActive = TRUE;
        s->retransmissionDeadline = now() + TRANSPORT_RTO_MS;
    }
    uint16_t generateISN() {
        return 100 + (call Random.rand16() % 4096);
    }
    //calculate free space in this connection's 128-byte receive buffer
    uint8_t window(socket_store_t *s) {
        return SOCKET_BUFFER_SIZE - (s->nextExpected - s->readBase);
    }
    //return the next expected sequence number, including a received FIN when present
    uint16_t ackNumber(socket_store_t *s) {
        return s->nextExpected + (s->finReceived ? 1 : 0);
    }
    //print the connection endpoints, descriptor, and current transport event for debugging
    void logState(socket_store_t *s, char *eventName) {
        dbg("Project3TGen", "t=%lu node=%u conn=%u:%u->%u:%u fd=%u %s\n", (unsigned long)now(),
            TOS_NODE_ID, s->localAddr, s->src, s->dest.addr, s->dest.port, (unsigned int)(s-sockets+1), eventName);
    }

// #endregion 

// #region Packet Transmission
    //encode a transport segment and send it through IP using normal routed unicast
    error_t sendSegment(uint16_t destination, TransportSegment *segment){
        uint8_t payload[PACKET_MAX_PAYLOAD_SIZE];
        uint8_t length;

        length = encodeSegment(segment, payload, PACKET_MAX_PAYLOAD_SIZE);

        if (length == 0)
            return FAIL;

        return call IP.send(destination, PROTOCOL_TCP, payload, length);
    }
    //build and send a control segment such as SYN, ACK, FIN, or WINDOW_CHECK
    error_t sendControl(socket_store_t *s, uint8_t flags, uint16_t seq, uint16_t ack){
        TransportSegment segment;

        segment.srcPort = s->src;
        segment.destPort = s->dest.port;

        segment.flags = flags;
        segment.seq = seq;
        segment.ack = ack;

        segment.window = window(s);

        segment.length = 0;

        return sendSegment(s->dest.addr, &segment);    
    }

    //acknowledge received bytes and advertise current receive-buffer space
    void sendAck(socket_store_t *s) {
        uint16_t seq = s->nextSend;
        error_t result;

        if (s->finSent)
            seq++;

        result = sendControl(s, TP_FLAG_ACK, seq, ackNumber(s));
        s->ackPending = result != SUCCESS;

        dbg("Project3TGen",
            "t=%lu node=%u conn=%u:%u->%u:%u fd=%u "
            "ACK_TX ack=%u accepted=%u\n",
            (unsigned long)now(),
            TOS_NODE_ID,
            s->localAddr, s->src,
            s->dest.addr, s->dest.port,
            (unsigned int)(s - sockets + 1),
            ackNumber(s),
            result == SUCCESS);
    }

    //send or retransmit data from the circular buffer using its original sequence numbers
    error_t sendData(socket_store_t *s, uint16_t seq, uint8_t length, bool retry) {
        TransportSegment segment;
        uint8_t i;

        segment.srcPort = s->src;
        segment.destPort = s->dest.port;
        segment.flags = TP_FLAG_DATA;
        segment.seq = seq;
        segment.ack = 0;
        segment.window = window(s);
        segment.length = length;

        for (i = 0; i < length; i++) {
            segment.data[i] = s->sendBuff[(seq + i) % SOCKET_BUFFER_SIZE];
        }

        if (sendSegment(s->dest.addr, &segment) != SUCCESS)
            return FAIL;

        dbg("Project3TGen", "t=%lu node=%u conn=%u:%u->%u:%u %s seq=%u len=%u peerWnd=%u\n",
            (unsigned long)now(), TOS_NODE_ID, s->localAddr, s->src, s->dest.addr, s->dest.port,
            retry ? "DATA_RETX" : "DATA_TX", seq, length, s->peerWindow);
        return SUCCESS;
    }

// #endregion

// #region Socket Management
    //start the shared transport timer (each socket has its own deadline).
    command void Transport.start() {
        call transportTimer.startPeriodic(TRANSPORT_TIMER_MS);
    }
    //allocate a local socket descriptor, or return 0 if the table is full
    command socket_t Transport.socket(){
        int8_t index = allocateSocket();

        if (index < 0)
            return 0;

        return index + 1;
    }

    //assign a local node address and port while rejecting conflicting explicit binds
    command error_t Transport.bind(socket_t fd, socket_addr_t *addr) {
        int8_t index = socketIndex(fd);
        uint8_t i;

        if (index < 0 || addr == NULL)
            return FAIL;

        //a socket can only be bound once
        if (sockets[index].state != CLOSED || sockets[index].src != 0)
            return FAIL;

        if (addr->addr != TOS_NODE_ID || addr->port == 0)
            return FAIL;

        //check if another socket already uses this local port
        for (i = 0; i < MAX_NUM_OF_SOCKETS; i++) {
            if (i != index && sockets[i].used &&
                sockets[i].localAddr == addr->addr &&
                sockets[i].src == addr->port)
                return FAIL;
        }

        sockets[index].localAddr = addr->addr;
        sockets[index].src = addr->port;

        return SUCCESS;
    }

    //turn a bound socket into a listener with a limit on pending connections
    error_t startListening(socket_t fd, uint8_t maxPending) {
        int8_t index = socketIndex(fd);
        socket_store_t *s;

        if (index < 0 || maxPending == 0 ||
            maxPending > MAX_NUM_OF_SOCKETS - 1)
            return FAIL;

        s = &sockets[index];

        if (s->state != CLOSED || s->src == 0)
            return FAIL;

        if (findListener(s->localAddr, s->src) >= 0)
            return FAIL;

        s->maxPending = maxPending;
        s->state = LISTEN;

        logState(s, "LISTEN");
        return SUCCESS;
    }

    //start listening with the default pending-connection capacity from Project 3
    command error_t Transport.listen(socket_t fd) {
        return startListening(fd, MAX_NUM_OF_SOCKETS - 1);
    }

    //Project 4 allows us to choose the connection limit
    command error_t Transport.listenBacklog(socket_t fd, uint8_t maxPending) {
        return startListening(fd, maxPending);
    }

    //return one established connection that has not yet been accepted. otherwise would-block
    command socket_t Transport.accept(socket_t fd) {
        int8_t index = socketIndex(fd);
        uint8_t i;

        if (index < 0)
            return 0;

        if (sockets[index].state != LISTEN) {
            sockets[index].lastResult = SOCKET_BAD_STATE;
            return 0;
        }

        for (i = 0; i < MAX_NUM_OF_SOCKETS; i++) {
            if (sockets[i].used &&
                !sockets[i].activeOpen &&
                sockets[i].state == ESTABLISHED &&
                sockets[i].localAddr == sockets[index].localAddr &&
                sockets[i].src == sockets[index].src &&
                sockets[i].acceptedPending) {

                sockets[i].acceptedPending = FALSE;
                return i + 1;
            }
        }
        sockets[index].lastResult = SOCKET_WOULD_BLOCK;
        return 0;
    }
    //find a connected descriptor using the remote node and both port numbers
    command socket_t Transport.lookup(uint16_t remote, uint8_t localPort, uint8_t remotePort) {
        int8_t index = findConnection(TOS_NODE_ID, localPort, remote, remotePort);
        if (index < 0)
            return 0;
        return index + 1;
    }
    //return the result of the last socket operation, including WOULD_BLOCK or EOF
    command uint8_t Transport.status(socket_t fd) {
        int8_t index = socketIndex(fd);

        if (index < 0)
            return SOCKET_INVALID;

        return sockets[index].lastResult;
    }

// #endregion

// #region Three-Way Handshake
    //begin the client-side three-way handshake by initializing state and sending SYN
    command error_t Transport.connect(socket_t fd, socket_addr_t *addr){
        int8_t index = socketIndex(fd);
        socket_store_t *s;

        if (index < 0 || addr == NULL)
            return FAIL;
        
        s = &sockets[index];

        if (s->state != CLOSED || s->src == 0)
            return FAIL;

        if (addr->addr == 0 || addr->addr > 255 ||
        addr->addr == TOS_NODE_ID || addr->port == 0)
        return FAIL;
        //prevent duplicate connections
        if (findConnection(s->localAddr, s->src, addr->addr, addr->port) >= 0)
            return FAIL;

        //assign remote endpoint
        s->dest.addr = addr->addr;
        s->dest.port = addr->port;

        //initialize connection
        s->localISN = generateISN();
        s->peerWindow = 0;
        s->sendWindow = 3 * TP_MAX_DATA_SIZE;
        s->retryCount = 0;

        s->state = SYN_SENT;
        s->activeOpen = TRUE;

        //transmit SYN
        s->synSubmitted = sendControl(s, TP_FLAG_SYN, s->localISN, 0) == SUCCESS;

        //set retransmission deadline
        s->timerActive = TRUE;
        s->retransmissionDeadline = call transportTimer.getNow() + TRANSPORT_RTO_MS;

        dbg("Project3TGen",
            "Node %d: conn=%d:%d->%d:%d SYN_SENT seq=%u submitted=%d\n",
            TOS_NODE_ID,
            s->localAddr, s->src,
            s->dest.addr, s->dest.port,
            s->localISN, s->synSubmitted);

        return SUCCESS;
    }
    //send the server's SYN-ACK using its own initial sequence number
    error_t sendSynAck(socket_store_t *s) {
        error_t result;

        result = sendControl(s, TP_FLAG_SYN | TP_FLAG_ACK,
                             s->localISN, s->remoteISN + 1);
                    
        if (result == SUCCESS)
            s->synSubmitted = TRUE;
        
        return result;
    }
    //process an incoming SYN, check the listener backlog, and create or reuse a connection
    void handleSyn(uint16_t source, TransportSegment *segment) {

        int8_t index;
        int8_t listener;
        socket_store_t *s;

        // Validate the SYN
        if (segment->flags != TP_FLAG_SYN ||
            segment->length != 0 ||
            segment->ack != 0)
            return;

        if (source == 0 || source > 255 ||
            source == TOS_NODE_ID ||
            segment->seq > 65533U)
            return;

        //check for existing connection
        index = findConnection(TOS_NODE_ID, segment->destPort, source, segment->srcPort);

        if (index >= 0) {
            s = &sockets[index];

            if (!s->activeOpen &&
                s->remoteISN == segment->seq &&
                (s->state == SYN_RCVD || s->state == ESTABLISHED)) {
                sendSynAck(s);
            }

            return;
        }
        //check if a server is listening
        listener = findListener(TOS_NODE_ID, segment->destPort);

        if (listener < 0)
            return;

        //check if the listener has room for another connection
        if (countPending(listener) >= sockets[listener].maxPending)
            return;

        //allocate independent connection
        index = allocateSocket();

        if (index < 0)
            return;

        s = &sockets[index];

        //initialize connection endpoints
        s->src = segment->destPort;
        s->dest.addr = source;
        s->dest.port = segment->srcPort;

        //initialize seq numbers
        s->localISN = generateISN();
        s->remoteISN = segment->seq;

        s->sendBase = s->localISN + 1;
        s->nextSend = s->localISN + 1;
        s->writeEnd = s->localISN + 1;

        s->readBase = s->remoteISN + 1;
        s->nextExpected = s->remoteISN + 1;

        //initialize windows
        s->sendWindow = 3 * TP_MAX_DATA_SIZE;
        s->peerWindow = segment->window;

        //update connection state
        s->state = SYN_RCVD;
        s->retryCount = 0;

        //send SYN-ACK
        sendSynAck(s);

        //start retransmission tracking
        s->timerActive = TRUE;
        s->retransmissionDeadline = call transportTimer.getNow() + TRANSPORT_RTO_MS;

        dbg("Project3TGen",
            "Node %d: conn=%d:%d->%d:%d SYN_RCVD seq=%u ack=%u submitted=%d\n",
            TOS_NODE_ID,
            s->localAddr, s->src,
            s->dest.addr, s->dest.port,
            s->localISN, s->nextExpected,
            s->synSubmitted);
    }
    //validate SYN-ACK, send the final ACK, and establish the client connection
    void handleSynAck(uint16_t source, TransportSegment *segment){
        int8_t index;
        socket_store_t *s;

        index = findConnection(TOS_NODE_ID, segment->destPort, source, segment->srcPort);

        if (index < 0)
            return;

        s = &sockets[index];

        //validate the SYN-ACK
        if (segment->flags != (TP_FLAG_SYN | TP_FLAG_ACK) ||
            segment->length != 0 ||
            segment->seq > 65533U ||
            segment->ack != s->localISN + 1 ||
            !s->synSubmitted ||
            !s->activeOpen || s->failed)
            return;

        //handle retransmitted SYN-ACK
        if (s->state != SYN_SENT) {
            if (segment->seq == s->remoteISN) {
                sendControl(s, TP_FLAG_ACK, s->localISN + 1, s->remoteISN + 1);
            }
            return;
        }

        //send final handshake ACK
        if (sendControl(s, TP_FLAG_ACK,
                        s->localISN + 1,
                        segment->seq + 1) != SUCCESS)
            return;

        //initialize sequence numbers
        s->remoteISN = segment->seq;

        s->sendBase = s->localISN + 1;
        s->nextSend = s->localISN + 1;
        s->writeEnd = s->localISN + 1;

        s->readBase = s->remoteISN + 1;
        s->nextExpected = s->remoteISN + 1;

        s->peerWindow = segment->window;

        //complete client-side setup
        s->timerActive = FALSE;
        s->retryCount = 0;
        s->state = ESTABLISHED;
        progress(s);

        dbg("Project3TGen",
            "Node %d: conn=%d:%d->%d:%d ESTABLISHED sendBase=%u nextExpected=%u\n",
            TOS_NODE_ID,
            s->localAddr, s->src,
            s->dest.addr, s->dest.port,
            s->sendBase, s->nextExpected);

        signal Transport.connectDone(index + 1, SUCCESS);
    }

    //complete server-side setup and mark the new connection ready for accept()
    void handleHandshakeAck(uint16_t source, TransportSegment *segment) {
        int8_t index;
        int8_t listener;
        socket_store_t *s;

        index = findConnection(TOS_NODE_ID, segment->destPort, source, segment->srcPort);

        if (index < 0)
            return;

        s = &sockets[index];

        //validate the final ACK
        if (s->state != SYN_RCVD ||
            !s->synSubmitted ||
            segment->flags != TP_FLAG_ACK ||
            segment->length != 0 ||
            segment->seq != s->remoteISN + 1 ||
            segment->ack != s->localISN + 1)
            return;

        s->peerWindow = segment->window;

        //complete server-side setup
        s->timerActive = FALSE;
        s->retryCount = 0;
        s->state = ESTABLISHED;
        progress(s);

        dbg("Project3TGen",
            "Node %d: conn=%d:%d->%d:%d ESTABLISHED sendBase=%u nextExpected=%u\n",
            TOS_NODE_ID,
            s->localAddr, s->src,
            s->dest.addr, s->dest.port,
            s->sendBase, s->nextExpected);

        listener = findListener(s->localAddr, s->src);

        if (listener >= 0) {
            s->acceptedPending = TRUE;

            signal Transport.accepted(listener + 1, index + 1);
        }
    }

// #endregion

// #region Reliable Data Transfer
    //copy as many application bytes as fit into the send buffer and report the accepted count
    command uint16_t Transport.write(socket_t fd, uint8_t *buff, uint16_t bufflen) {
        int8_t index = socketIndex(fd);
        uint16_t count = 0;
        socket_store_t *s;

        if (index < 0)
            return 0;

        s = &sockets[index];

        if (s->failed) {
            s->lastResult = SOCKET_FAILED;
            return 0;
        }

        if (s->state != ESTABLISHED || s->closeRequested) {
            s->lastResult = SOCKET_BAD_STATE;
            return 0;
        }

        if (bufflen == 0) {
            s->lastResult = SOCKET_OK;
            return 0;
        }

        if (buff == NULL) {
            s->lastResult = SOCKET_BAD_ARGUMENT;
            return 0;
        }

        if (s->writeEnd == s->sendBase)
            progress(s);

        //copy as many bytes as the send buffer can hold
        while (count < bufflen &&
            s->writeEnd - s->sendBase < SOCKET_BUFFER_SIZE &&
            s->writeEnd < 65534U) {

            s->sendBuff[s->writeEnd % SOCKET_BUFFER_SIZE] = buff[count];
            s->writeEnd++;
            count++;
        }

        if (count > 0)
            s->lastResult = SOCKET_OK;
        else if (s->writeEnd >= 65534U)
            s->lastResult = SOCKET_FAILED;
        else
            s->lastResult = SOCKET_WOULD_BLOCK;

        return count;
    }

    //give the application available in-order bytes and distinguish no data from EOF
    command uint16_t Transport.read(socket_t fd, uint8_t *buff, uint16_t bufflen) {
        int8_t index = socketIndex(fd);
        uint16_t count = 0;
        socket_store_t *s;

        if (index < 0)
            return 0;

        s = &sockets[index];

        if (s->failed) {
            s->lastResult = SOCKET_FAILED;
            return 0;
        }

        //reading is not allowed before a connection is established
        if (s->state == CLOSED || s->state == LISTEN ||
            s->state == SYN_SENT || s->state == SYN_RCVD) {
            s->lastResult = SOCKET_BAD_STATE;
            return 0;
        }

        if (bufflen == 0) {
            s->lastResult = SOCKET_OK;
            return 0;
        }

        if (buff == NULL) {
            s->lastResult = SOCKET_BAD_ARGUMENT;
            return 0;
        }

        //copy available bytes into the application's buffer
        while (count < bufflen && s->readBase < s->nextExpected) {
            buff[count] = s->rcvdBuff[s->readBase % SOCKET_BUFFER_SIZE];
            s->readBase++;
            count++;
        }

        if (count > 0) {
            s->lastResult = SOCKET_OK;

            //advertise the newly available receive space
            s->ackPending = TRUE;
        }
        else if (s->finReceived) {
            s->lastResult = SOCKET_EOF;
        }
        else {
            s->lastResult = SOCKET_WOULD_BLOCK;
        }

        return count;
    }

    //project 3 loss test
    command void Transport.dropNextData() {
        testDropNextData = TRUE;
    }
    //process cumulative ACKs, advance the sender window, and update peer flow-control space
    void handleAck(uint16_t source, TransportSegment *segment) {
        int8_t index = findConnection(TOS_NODE_ID, segment->destPort, source, segment->srcPort);
        socket_store_t *s;
        uint16_t count;

        if (index < 0)
            return;
        s = &sockets[index];

        if (s->state == SYN_RCVD) {
            handleHandshakeAck(source, segment);
            return;
        }
        if (s->state == SYN_SENT || s->state == TIME_WAIT || s->failed)
            return;

        dbg("Project3TGen",
            "t=%lu node=%u conn=%u:%u->%u:%u fd=%u "
            "ACK_SEEN ack=%u base=%u next=%u\n",
            (unsigned long)now(),
            TOS_NODE_ID,
            s->localAddr, s->src,
            s->dest.addr, s->dest.port,
            (unsigned int)(s - sockets + 1),
            segment->ack,
            s->sendBase,
            s->nextSend);

        //an ACK for FIN consumes sequence space but acknowledges no data bytes
        if (s->finSent && segment->ack == s->finSeq + 1) {
            if (s->finAcknowledged)
                return;
            s->finAcknowledged = TRUE;
            s->timerActive = FALSE;
            s->retryCount = 0;
            progress(s);
            logState(s, "FIN_ACK_RX");
            if (s->finReceived) {
                enterTimeWait(s);
            } else {
                s->state = FIN_WAIT_2;
                logState(s, "FIN_WAIT_2");
            }
            return;
        }

        
        //reject ACKs outside the transmitted range
        if (segment->ack < s->sendBase || segment->ack > s->nextSend)
            return;

        //number of newly acknowledged bytes
        count = segment->ack - s->sendBase;

        //update the receiver's advertised window
        s->peerWindow = segment->window;

        //stop checking when the receiver has space
        if (s->peerWindow > 0) {
            s->windowCheckActive = FALSE;
        }

        if (count > 0) {
            //move the send window forward
            s->sendBase = segment->ack;

            s->retryCount = 0;
            progress(s);

            //keep the timer active if DATA is still outstanding
            if (s->sendBase < s->nextSend) {
                arm(s);
            } else {
                s->timerActive = FALSE;
            }

           dbg("Project3TGen",
                "t=%lu node=%u conn=%u:%u->%u:%u fd=%u "
                "ACK_RX ack=%u wnd=%u outstanding=%u\n",
                (unsigned long)now(),
                TOS_NODE_ID,
                s->localAddr,
                s->src,
                s->dest.addr,
                s->dest.port,
                (unsigned int)(s - sockets + 1),
                segment->ack,
                s->peerWindow,
                s->nextSend - s->sendBase);

            signal Transport.acknowledged(index + 1, count);
        }
    }

    //accept only the next expected bytes, discard duplicates or gaps, and send an ACK
    void handleData(uint16_t source, TransportSegment *segment) {
        int8_t index = findConnection(TOS_NODE_ID, segment->destPort, source, segment->srcPort);
        socket_store_t *s;
        uint8_t i;

        if (index < 0)
            return;
        s = &sockets[index];
        if (s->failed || s->state == SYN_SENT || s->state == SYN_RCVD)
            return;

        //test: discard one incoming DATA at the receiver
        if (testDropNextData && s->state == ESTABLISHED) {
            testDropNextData = FALSE;
            dbg("Project3TGen", "t=%lu node=%u TEST_DROP seq=%u len=%u\n",
                (unsigned long)now(), TOS_NODE_ID, segment->seq, segment->length);
            return;
        }

        if (!s->finReceived && segment->seq == s->nextExpected &&
            segment->length <= window(s) && (uint32_t)segment->seq + segment->length <= 65534UL) {
            for (i = 0; i < segment->length; i++) {
                s->rcvdBuff[(segment->seq + i) % SOCKET_BUFFER_SIZE] = segment->data[i];
            }
            s->nextExpected += segment->length;
            progress(s);

            dbg("Project3TGen", "t=%lu node=%u DATA_RX seq=%u len=%u ack=%u wnd=%u\n",
                (unsigned long)now(), TOS_NODE_ID, segment->seq, segment->length, ackNumber(s), window(s));
        } else {
            dbg("Project3TGen",
                "t=%lu node=%u conn=%u:%u->%u:%u fd=%u "
                "DATA_DISCARD seq=%u expected=%u len=%u wnd=%u fin=%u\n",
                (unsigned long)now(),
                TOS_NODE_ID,
                s->localAddr,
                s->src,
                s->dest.addr,
                s->dest.port,
                (unsigned int)(s - sockets + 1),
                segment->seq,
                s->nextExpected,
                segment->length,
                window(s),
                s->finReceived);
        }
        //duplicate or out-of-order data receives the same ACK
        sendAck(s);
    }

    //reply to a zero-window probe with the receiver's current available space
    void handleWindowCheck(uint16_t source, TransportSegment *segment) {
        int8_t index = findConnection(TOS_NODE_ID,
                                     segment->destPort,
                                     source,
                                     segment->srcPort);
        socket_store_t *s;

        if (index < 0)
            return;

        s = &sockets[index];

        if (s->failed ||
            (s->state != ESTABLISHED && s->state != CLOSE_WAIT))
            return;

        dbg("Project3TGen",
            "t=%lu node=%u WINDOW_CHECK_RX wnd=%u\n",
            (unsigned long)now(), TOS_NODE_ID, window(s));

        //send an ACK with our current receive window
        sendAck(s);
    }


// #endregion

 // #region Connection Teardown
    //keep closing state for a short period so delayed or duplicate FINs can be handled
    void enterTimeWait(socket_store_t *s) {
        s->state = TIME_WAIT;
        s->timerActive = FALSE;
        s->timeWaitDeadline = now() + TRANSPORT_TIME_WAIT_MS;
        logState(s, "TIME_WAIT");
    }
    //accept FIN in order, acknowledge it, and advance the connection-close state
    void handleFin(uint16_t source, TransportSegment *segment) {
        int8_t index = findConnection(TOS_NODE_ID, segment->destPort, source, segment->srcPort);
        socket_store_t *s;

        if (index < 0)
            return;
        s = &sockets[index];
        if (s->failed || s->state == SYN_SENT || s->state == SYN_RCVD)
            return;

        if (s->finReceived) {
            if (segment->seq == s->nextExpected) {
                sendAck(s);
                if (s->state == TIME_WAIT)
                    s->timeWaitDeadline = now() + TRANSPORT_TIME_WAIT_MS;
            }
            return;
        }
        if (segment->seq != s->nextExpected || segment->seq > 65534U) {
            sendAck(s);
            return;
        }

        s->finReceived = TRUE;
        //the server automatically requests its own close on FIN
        s->closeRequested = TRUE;
        progress(s);
        logState(s, "FIN_RX");
        sendAck(s);

        if (s->finAcknowledged) {
            enterTimeWait(s);
        } else if (s->finSent) {
            s->state = CLOSING;
            logState(s, "CLOSING");
        } else {
            s->state = CLOSE_WAIT;
            logState(s, "CLOSE_WAIT");
        }
    }
    //stop a listener immediately or request a graceful close for a connected socket
    command error_t Transport.close(socket_t fd) {
        int8_t index = socketIndex(fd);
        socket_store_t *s;

        if (index < 0)
            return FAIL;

        s = &sockets[index];

        //project 4: closing a listener stops new connections
        //already-accepted sockets have independent records
        if (s->state == LISTEN) {
            s->state = CLOSED;
            s->maxPending = 0;
            s->used = FALSE;

            dbg("Project4Sockets",
                "t=%lu node=%u fd=%u TRANSPORT_LISTENER_CLOSED\n",
                (unsigned long)now(),
                TOS_NODE_ID, fd);

            return SUCCESS;
        }

        //existing connected-socket behavior remains unchanged
        if (s->state != ESTABLISHED && s->state != CLOSE_WAIT)
            return FAIL;

        s->closeRequested = TRUE;
        progress(s);

        return SUCCESS;
    }

    //make a closed socket record available for reuse
    command error_t Transport.release(socket_t fd) {
        int8_t index = socketIndex(fd);
        if (index < 0 || sockets[index].state != CLOSED)
            return FAIL;
        sockets[index].used = FALSE;
        return SUCCESS;
    }
 // #endregion

// #region Retransmission and Timeouts
    //mark a connection failed after retry or stall limits and begin bounded cleanup
    void failConnection(uint8_t index) {
        socket_store_t *s = &sockets[index];
        bool opening = s->state == SYN_SENT;

        logState(s, "FAIL retry/stall limit");
        s->failed = TRUE;
        s->ackPending = FALSE;
        enterTimeWait(s);
        if (opening)
            signal Transport.connectDone(index + 1, FAIL);
    }
    //service each active connection: ACKs, retries, window probes, data, FIN, and cleanup
    event void transportTimer.fired() {
        uint8_t i, length;
        uint8_t retryLength;

        uint16_t remaining;
        uint16_t outstanding;
        uint16_t retryCursor;

        uint32_t current = now();
        socket_store_t *s;

        for (i = 0; i < MAX_NUM_OF_SOCKETS; i++) {
            s = &sockets[i];
            if (!s->used || s->state == CLOSED || s->state == LISTEN)
                continue;

            if (s->ackPending && !s->failed)
                sendAck(s);

            if (s->state == TIME_WAIT) {
                if (due(current, s->timeWaitDeadline) && s->readBase == s->nextExpected &&
                    !s->ackPending) {
                    s->state = CLOSED;
                    logState(s, "CLOSED");
                    // Free before notifying the application; do not clear a newly allocated socket.
                    s->used = FALSE;
                    signal Transport.closed(i + 1, s->failed ? FAIL : SUCCESS);
                }
                continue;
            }

            //retransmit the same logical sequence number when its deadline expires
            if (s->timerActive && due(current, s->retransmissionDeadline)) {
                if (s->retryCount >= TRANSPORT_MAX_RETRIES) {
                    failConnection(i);
                    continue;
                }
                s->retryCount++;
                logState(s, "TIMEOUT_RETRY");

                if (s->state == SYN_SENT) {
                    if (sendControl(s, TP_FLAG_SYN, s->localISN, 0) == SUCCESS)
                        s->synSubmitted = TRUE;
                } else if (s->state == SYN_RCVD) {
                    sendSynAck(s);
                } else if (s->finSent && !s->finAcknowledged) {
                    sendControl(s, TP_FLAG_FIN, s->finSeq, 0);
                
                } else if (s->nextSend > s->sendBase) {

                    // Start retransmitting from the oldest unacknowledged byte
                    retryCursor = s->sendBase;

                    // Retransmit all outstanding DATA in smaller packets
                    while (retryCursor < s->nextSend) {

                        remaining = s->nextSend - retryCursor;

                        // Each packet can carry at most 11 bytes
                        retryLength = TP_MAX_DATA_SIZE;

                        if (remaining < retryLength)
                            retryLength = remaining;

                        // Retransmit using the original sequence numbers
                        if (sendData(s, retryCursor, retryLength, TRUE) != SUCCESS)
                            break;

                        // Move to the next outstanding byte
                        retryCursor += retryLength;
                    }
                }

                arm(s);
                continue;
            }

            if (s->state == SYN_SENT || s->state == SYN_RCVD || s->finSent) {
                if (s->state == FIN_WAIT_2 && due(current, s->progressDeadline))
                    failConnection(i);
                continue;
            }


            //check if the receiver has space again
            if (s->state == ESTABLISHED &&
                s->peerWindow == 0 &&
                s->writeEnd > s->nextSend &&
                s->nextSend == s->sendBase) {

                if (!s->windowCheckActive) {
                    s->windowCheckActive = TRUE;
                    s->windowCheckDeadline = current + TRANSPORT_WINDOW_CHECK_MS;

                } else if (due(current, s->windowCheckDeadline)) {

                    //ask the receiver for its current window size
                    if (sendControl(s, TP_FLAG_WINDOW_CHECK,
                                    s->nextSend, 0) == SUCCESS) {

                        dbg("Project3TGen",
                            "t=%lu node=%u WINDOW_CHECK_TX peerWnd=%u\n",
                            (unsigned long)current,
                            TOS_NODE_ID, s->peerWindow);
                    }

                    // Try again later if the response is lost.
                    s->windowCheckDeadline = current + TRANSPORT_WINDOW_CHECK_MS;
                }

            } else {
                s->windowCheckActive = FALSE;
            }


            
            // Sliding window: allow multiple DATA segments in flight
            outstanding = s->nextSend - s->sendBase;

            if (s->writeEnd > s->nextSend &&
                outstanding < s->sendWindow &&
                outstanding < s->peerWindow) {

                // How many application bytes are waiting to be sent?
                remaining = s->writeEnd - s->nextSend;

                length = TP_MAX_DATA_SIZE;

                if (remaining < length)
                    length = remaining;

                // Do not exceed our local send window
                if (s->sendWindow - outstanding < length)
                    length = s->sendWindow - outstanding;

                // Do not exceed the receiver's advertised window
                if (s->peerWindow - outstanding < length)
                    length = s->peerWindow - outstanding;

                if (length > 0 &&
                    sendData(s, s->nextSend, length, FALSE) == SUCCESS) {

                    s->nextSend += length;

                    // Only start a new retransmission timer
                    // when there was no outstanding DATA.
                    if (outstanding == 0) {
                        s->retryCount = 0;
                        arm(s);
                    }
                }
            } else if (s->closeRequested && s->sendBase == s->writeEnd && !s->finSent) {
                // FIN is sent only after all queued data has been acknowledged
                s->finSeq = s->writeEnd;
                if (sendControl(s, TP_FLAG_FIN, s->finSeq, 0) == SUCCESS) {
                    s->finSent = TRUE;
                    s->state = s->finReceived ? LAST_ACK : FIN_WAIT_1;
                    logState(s, s->finReceived ? "LAST_ACK" : "FIN_WAIT_1");
                    s->retryCount = 0;
                    arm(s);
                }
            }

            if (!s->timerActive && ((s->writeEnd > s->nextSend && s->peerWindow > 0) ||
                                    s->closeRequested) && due(current, s->progressDeadline)) {
                if (s->writeEnd == s->nextSend || s->peerWindow > 0)
                    failConnection(i);
            }
        }
    }
    
// #endregion

// #region Incoming Packet Processing
    //validate an incoming TCP-like packet and dispatch it to the correct handler
    error_t receiveTransport(pack *packet) {
        TransportSegment segment;
        uint8_t payload[PACKET_MAX_PAYLOAD_SIZE];

        //validate network packet
        if (packet == NULL)
            return FAIL;

        if (packet->protocol != PROTOCOL_TCP ||
            packet->dest != TOS_NODE_ID)
            return FAIL;

        //copy transport payload
        memcpy(payload, packet->payload,
            PACKET_MAX_PAYLOAD_SIZE);

        //decode and validate segment
        if (!decodeSegment(payload,
                        PACKET_MAX_PAYLOAD_SIZE,
                        &segment))
            return FAIL;

        //dispatch the segment
        switch (segment.flags) {
            case TP_FLAG_SYN:
                handleSyn(packet->src, &segment);
                break;

            case TP_FLAG_SYN | TP_FLAG_ACK:
                handleSynAck(packet->src, &segment);
                break;

            case TP_FLAG_ACK:
                handleAck(packet->src, &segment);
                break;

            case TP_FLAG_DATA:
                handleData(packet->src, &segment);
                break;

            case TP_FLAG_FIN:
                handleFin(packet->src, &segment);
                break;

            case TP_FLAG_WINDOW_CHECK:
                handleWindowCheck(packet->src, &segment);
                break;

            default:
                return FAIL;
        }

        return SUCCESS;
    }
    //pass a transport packet into the shared receive/dispatch routine
    command error_t Transport.receive(pack *packet) {
        return receiveTransport(packet);
    }
    //process routed packets carrying the transport protocol
    event void IP.received(pack msg) {
        if (msg.protocol == PROTOCOL_TCP) {
            receiveTransport(&msg);
        }
    }
// #endregion
}