/*
 * ANDES Lab - University of California, Merced
 * This class provides the basic functions of a network node.
 *
 * @author UCM ANDES Lab
 * @date   2013/09/03
 *
 */
#include <Timer.h>
#include <string.h>
#include "includes/command.h"
#include "includes/packet.h"
#include "includes/CommandMsg.h"
#include "includes/sendInfo.h"
#include "includes/channels.h"
#include "includes/socket.h"

module Node{uses interface Boot;

uses interface SplitControl as AMControl;
uses interface Receive;
uses interface AMPacket;

uses interface SimpleSend as Sender;

uses interface CommandHandler;
uses interface NDiscovery; // added for Neighbor Discovery
uses interface Flooding;   // added for Flooding
// uses interface LinkState;
uses interface DistanceVector;
uses interface IP;
uses interface Transport;
uses interface Timer<TMilli> as testTimer;
}

implementation
{
   typedef struct {
      bool used, producer, ready;
      uint16_t target, accepted, acked, consumed, mismatches;

      //used for the zero-window test
      bool pauseReads;
      uint32_t readAfter;
   } TestConnection;

   TestConnection testConnections[MAX_NUM_OF_SOCKETS + 1];

   //track Project 4 listening sockets
   bool streamListeners[MAX_NUM_OF_SOCKETS + 1];
   // Remember the local port belonging to each listener descriptor.
   uint8_t streamListenerPorts[MAX_NUM_OF_SOCKETS + 1];



   enum {
      STREAM_MESSAGE_LEN = 256
   };

   typedef struct {
      bool used;
      bool client;
      bool ready;
      bool started;
      bool finished;
      bool paused;

      uint8_t tag;
      uint8_t localPort;

      // Track multiple messages on the same connection
      uint16_t messageLength;
      uint8_t messageNumber;
      uint16_t lineBytes;

      uint16_t sent;
      uint16_t received;
      uint16_t mismatches;

      uint8_t pending[16];
      uint8_t pendingCount;
      uint8_t pendingSent;
   } StreamConnection;

   StreamConnection streamConnections[MAX_NUM_OF_SOCKETS + 1];
   
   pack sendPackage;

   // Prototypes
   void makePack(pack * Package, uint16_t src, uint16_t dest, uint16_t TTL, uint16_t Protocol, uint16_t seq, uint8_t *payload, uint8_t length);

   event void Boot.booted()
   {
      call AMControl.start();
      call NDiscovery.start(); // start discovery/timing after boot
      call Flooding.start();   // start Flooding
      // call LinkState.start(); start link state routing
      call DistanceVector.start(); // start distance vector routing
      call Transport.start();
      call testTimer.startPeriodic(200);

      dbg(GENERAL_CHANNEL, "Booted\n");
   }

   event void AMControl.startDone(error_t err)
   {
      if (err == SUCCESS)
      {
         dbg(GENERAL_CHANNEL, "Radio On\n");
      }
      else
      {
         // Retry until successful
         call AMControl.start();
      }
   }

   event void Flooding.received(pack msg, uint16_t source)
   {
      // Link-State handles LSA packets, not Node
      if (msg.payload[0] == FLOOD_LSA)
      {
         return;
      }

      // Not addressed to us -- FloodingP has already forwarded it on.
      if (msg.dest != TOS_NODE_ID)
      {
         return;
      }

      if (msg.payload[0] == FLOOD_PING)
      {
         uint8_t replyPayload[FLOODING_MAX_PAYLOAD_SIZE];

         dbg(FLOODING_CHANNEL, "Node %d: ping from %d received: %s\n", TOS_NODE_ID, msg.src, &msg.payload[1]);

         replyPayload[0] = FLOOD_PING_REPLY;
         memcpy(&replyPayload[1], &msg.payload[1], FLOODING_MAX_PAYLOAD_SIZE - 1);

         makePack(&sendPackage, TOS_NODE_ID, msg.src, MAX_TTL, PROTOCOL_FLOODING, 0, replyPayload, FLOODING_MAX_PAYLOAD_SIZE);
         call Flooding.flood(sendPackage);
      }
      else if (msg.payload[0] == FLOOD_PING_REPLY)
      {
         dbg(FLOODING_CHANNEL, "Ping Reply: src=%d, dest=%d, seq=%d, TTL=%d, protocol=%d, payload=%s\n", msg.src, msg.dest, msg.seq, msg.TTL, msg.protocol, &msg.payload[1]);
      }
   }

   event void AMControl.stopDone(error_t err) {}

   event void IP.received(pack msg)
   {
      if (msg.protocol == PROTOCOL_PING)
      {
         dbg(ROUTING_CHANNEL, "Node %d: Received IP ping from %d\n",
             TOS_NODE_ID, msg.src);
         call IP.send(msg.src, PROTOCOL_PINGREPLY, msg.payload, PACKET_MAX_PAYLOAD_SIZE);
      }
      else if (msg.protocol == PROTOCOL_PINGREPLY)
      {
         dbg(ROUTING_CHANNEL, "Node %d: Received IP PingReply from %d, payload %s\n",
             TOS_NODE_ID, msg.src, msg.payload);

         dbg("Project3TGen", "t=%lu node=%u PING_REPLY from=%u\n", (unsigned long)call testTimer.getNow(),
            TOS_NODE_ID, msg.src);
      }
   }

   event message_t *Receive.receive(message_t * msg, void *payload, uint8_t len)
   {

      dbg(GENERAL_CHANNEL, "Packet Received\n");

      if (len == sizeof(pack))
      {
         pack *myMsg = (pack *)payload;
         // check whether this is a neighbor-discovery packet.
         if (myMsg->protocol == PROTOCOL_NEIGHBOR)
         {
            // dbg(NEIGHBOR_CHANNEL, "Node %d received discovery from node %d\n", TOS_NODE_ID, myMsg->src);
            call NDiscovery.receive(*myMsg, myMsg->src);

            return msg;
         }
         if (myMsg->protocol == PROTOCOL_DV)
         {
            call DistanceVector.receive(*myMsg, call AMPacket.source(msg));
            return msg;
         }
         if (myMsg->protocol == PROTOCOL_FLOODING)
         {
            call Flooding.receive(*myMsg, call AMPacket.source(msg));
            return msg;
         }
         if (myMsg->protocol == PROTOCOL_IP ||
             myMsg->protocol == PROTOCOL_PING ||
             myMsg->protocol == PROTOCOL_PINGREPLY ||
             myMsg->protocol == PROTOCOL_TCP)
         {
            call IP.receive(*myMsg);
            return msg;
         }

         dbg(GENERAL_CHANNEL, "Package Payload: %s\n", myMsg->payload);
         return msg;
      }

      dbg(GENERAL_CHANNEL, "Unknown Packet Type %d\n", len);

      return msg;
   }

   event void CommandHandler.ping(uint16_t destination, uint8_t *payload)
   {
      dbg(GENERAL_CHANNEL, "Node %d: Sending IP ping to %d\n",
          TOS_NODE_ID, destination);

      call IP.send(destination, PROTOCOL_PING, payload, PACKET_MAX_PAYLOAD_SIZE);
   }

   event void NDiscovery.neighborChanged() {}

   event void CommandHandler.printNeighbors()
   {
      call NDiscovery.printNeighbors();
   }

   event void CommandHandler.printRouteTable()
   {
      call DistanceVector.printRoutingTable();
   }
   event void DistanceVector.routeChanged() {}

   event void CommandHandler.printLinkState() {}

   event void CommandHandler.printDistanceVector() {}

   event void CommandHandler.setTestServer(uint8_t port) {
      socket_t fd = call Transport.socket();
      socket_addr_t local;
      local.addr=TOS_NODE_ID; local.port=port;
      if(!fd || call Transport.bind(fd,&local)!=SUCCESS || call Transport.listen(fd)!=SUCCESS) {
         if(fd) call Transport.release(fd);
         dbg("Project3TGen","t=%lu node=%u SERVER_FAIL port=%u\n",(unsigned long)call testTimer.getNow(),TOS_NODE_ID,port);
      }
      else {
         //only pause reads when testing port 21
         testConnections[fd].pauseReads = (port == 21);
      }
   }

   event void CommandHandler.setTestClient(uint16_t server, uint8_t srcPort, uint8_t destPort, uint16_t total) {
      socket_t fd=call Transport.socket();
      socket_addr_t local, remote;
      local.addr=TOS_NODE_ID; local.port=srcPort; remote.addr=server; remote.port=destPort;
      if(!fd || !total || total>60000U) {
         if(fd) call Transport.release(fd);
         dbg("Project3TGen","t=%lu node=%u CLIENT_FAIL allocation/length\n",(unsigned long)call testTimer.getNow(),TOS_NODE_ID); return;
      }
      memset(&testConnections[fd],0,sizeof(TestConnection));
      testConnections[fd].used=TRUE; testConnections[fd].producer=TRUE; testConnections[fd].target=total;
      if(call Transport.bind(fd,&local)!=SUCCESS || call Transport.connect(fd,&remote)!=SUCCESS) {
         testConnections[fd].used=FALSE; call Transport.release(fd);
         dbg("Project3TGen","t=%lu node=%u CLIENT_FAIL bind/connect\n",(unsigned long)call testTimer.getNow(),TOS_NODE_ID);
      }
   }

   event void CommandHandler.setAppServer() {}

   event void CommandHandler.setAppClient() {}

   event void CommandHandler.streamServer(uint8_t port) {
      socket_t fd;
      socket_addr_t local;

      fd = call Transport.socket();

      if (!fd) {
         dbg("Project4Sockets",
               "t=%lu node=%u SERVER_FAIL no sockets\n",
               (unsigned long)call testTimer.getNow(), TOS_NODE_ID);
         return;
      }

      local.addr = TOS_NODE_ID;
      local.port = port;

      //create a listener that can hold two pending connections
      if (call Transport.bind(fd, &local) != SUCCESS ||
         call Transport.listenBacklog(fd, 2) != SUCCESS) {

         call Transport.release(fd);

         dbg("Project4Sockets",
               "t=%lu node=%u SERVER_FAIL port=%u\n",
               (unsigned long)call testTimer.getNow(),
               TOS_NODE_ID, port);
         return;
      }

      streamListeners[fd] = TRUE;
      streamListenerPorts[fd] = port;

      dbg("Project4Sockets",
         "t=%lu node=%u fd=%u STREAM_LISTEN port=%u maxPending=2\n",
         (unsigned long)call testTimer.getNow(),
         TOS_NODE_ID, fd, port);
   }

   event void CommandHandler.streamClient(uint8_t localPort, uint16_t server,
                                          uint8_t serverPort, uint8_t tag) {
      socket_t fd;
      socket_addr_t local, remote;

      fd = call Transport.socket();

      if (!fd) {
         dbg("Project4Sockets",
               "t=%lu node=%u CLIENT_FAIL no sockets\n",
               (unsigned long)call testTimer.getNow(), TOS_NODE_ID);
         return;
      }

      local.addr = TOS_NODE_ID;
      local.port = localPort;

      remote.addr = server;
      remote.port = serverPort;

      if (call Transport.bind(fd, &local) != SUCCESS ||
         call Transport.connect(fd, &remote) != SUCCESS) {

         call Transport.release(fd);

         dbg("Project4Sockets",
               "t=%lu node=%u fd=%u CLIENT_FAIL bind/connect\n",
               (unsigned long)call testTimer.getNow(),
               TOS_NODE_ID, fd);
         return;
      }

      memset(&streamConnections[fd], 0, sizeof(StreamConnection));

      streamConnections[fd].used = TRUE;
      streamConnections[fd].client = TRUE;
      streamConnections[fd].tag = tag;
      streamConnections[fd].localPort = localPort;

      streamConnections[fd].messageLength = STREAM_MESSAGE_LEN;
      streamConnections[fd].messageNumber = 1;

      dbg("Project4Sockets",
         "t=%lu node=%u fd=%u CONNECT_START local=%u:%u remote=%u:%u tag=%c\n",
         (unsigned long)call testTimer.getNow(),
         TOS_NODE_ID, fd,
         TOS_NODE_ID, localPort, server, serverPort, tag);
   }


   event void CommandHandler.streamStart(uint8_t localPort) {
      socket_t fd;

      for (fd = 1; fd <= MAX_NUM_OF_SOCKETS; fd++) {
         if (streamConnections[fd].used &&
               streamConnections[fd].client &&
               streamConnections[fd].localPort == localPort) {

               // If the previous message finished, prepare another message
               // using the same socket and established connection
               if (streamConnections[fd].finished) {
                  streamConnections[fd].sent = 0;
                  streamConnections[fd].received = 0;
                  streamConnections[fd].mismatches = 0;

                  streamConnections[fd].finished = FALSE;

                  // The second message is 32 bytes including newline.
                  streamConnections[fd].messageLength = 32;
                  streamConnections[fd].messageNumber++;
               }

               streamConnections[fd].started = TRUE;

               dbg("Project4App",
                  "t=%lu node=%u fd=%u STREAM_START tag=%c\n",
                  (unsigned long)call testTimer.getNow(),
                  TOS_NODE_ID, fd, streamConnections[fd].tag);
               return;
         }
      }

      dbg("Project4App",
         "t=%lu node=%u STREAM_START_FAIL port=%u\n",
         (unsigned long)call testTimer.getNow(),
         TOS_NODE_ID, localPort);
   }


   event void CommandHandler.streamReadControl(uint8_t fd, uint8_t paused) {
      StreamConnection *s;

      if (fd == 0 || fd > MAX_NUM_OF_SOCKETS)
         return;

      s = &streamConnections[fd];

      if (!s->used || !s->ready || s->client)
         return;

      s->paused = paused != 0;

      dbg("Project4App",
         "t=%lu node=%u fd=%u SERVER_%s\n",
         (unsigned long)call testTimer.getNow(),
         TOS_NODE_ID, fd,
         s->paused ? "PAUSE" : "RESUME");
   }


   event void CommandHandler.streamClose(uint8_t localPort) {
      socket_t fd;
      StreamConnection *s;

      for (fd = 1; fd <= MAX_NUM_OF_SOCKETS; fd++) {
         s = &streamConnections[fd];

         if (!s->used || !s->client ||
               s->localPort != localPort)
               continue;

         //For now, only close after a successful echo
         if (!s->ready || !s->finished ||
               s->mismatches != 0) {
               dbg("Project4Sockets",
                  "t=%lu node=%u fd=%u CLOSE_NOT_READY tag=%c\n",
                  (unsigned long)call testTimer.getNow(),
                  TOS_NODE_ID, fd, s->tag);
               return;
         }

         if (call Transport.close(fd) == SUCCESS) {
               dbg("Project4Sockets",
                  "t=%lu node=%u fd=%u CLOSE_START tag=%c\n",
                  (unsigned long)call testTimer.getNow(),
                  TOS_NODE_ID, fd, s->tag);
         } else {
               dbg("Project4Sockets",
                  "t=%lu node=%u fd=%u CLOSE_FAIL tag=%c\n",
                  (unsigned long)call testTimer.getNow(),
                  TOS_NODE_ID, fd, s->tag);
         }

         return;
      }
         // Project 4: Close a listening socket by its local port.
         // Accepted connections remain active.
      for (fd = 1; fd <= MAX_NUM_OF_SOCKETS; fd++) {

         if (!streamListeners[fd] ||
            streamListenerPorts[fd] != localPort)
            continue;

         if (call Transport.close(fd) == SUCCESS) {

            streamListeners[fd] = FALSE;
            streamListenerPorts[fd] = 0;

            dbg("Project4Sockets",
                  "t=%lu node=%u fd=%u LISTENER_CLOSED port=%u\n",
                  (unsigned long)call testTimer.getNow(),
                  TOS_NODE_ID,
                  fd,
                  localPort);
         } else {
            dbg("Project4Sockets",
                  "t=%lu node=%u fd=%u LISTENER_CLOSE_FAIL port=%u\n",
                  (unsigned long)call testTimer.getNow(),
                  TOS_NODE_ID,
                  fd,
                  localPort);
         }
         return;
      }

      dbg("Project4Sockets",
         "t=%lu node=%u CLOSE_NO_SOCKET port=%u\n",
         (unsigned long)call testTimer.getNow(),
         TOS_NODE_ID, localPort);
   }


   void makePack(pack * Package, uint16_t src, uint16_t dest, uint16_t TTL, uint16_t protocol, uint16_t seq, uint8_t *payload, uint8_t length)
   {
      Package->src = src;
      Package->dest = dest;
      Package->TTL = TTL;
      Package->seq = seq;
      Package->protocol = protocol;
      memcpy(Package->payload, payload, length);
   }

    // Project 3 test application, separate from the transport engine.

   bool validTestFd(socket_t fd) { return fd > 0 && fd <= MAX_NUM_OF_SOCKETS; }


   event void CommandHandler.clientClose(uint16_t server,uint8_t srcPort,uint8_t destPort) {
      socket_t fd=call Transport.lookup(server,srcPort,destPort);
      if(validTestFd(fd) && testConnections[fd].used && testConnections[fd].accepted==testConnections[fd].target) {
         if(call Transport.close(fd)==SUCCESS) {
            dbg("Project3TGen","t=%lu node=%u fd=%u CLOSE_REQUEST\n",(unsigned long)call testTimer.getNow(),TOS_NODE_ID,fd); return;
         }
      }
      dbg("Project3TGen","t=%lu node=%u CLOSE_FAIL not ready\n",(unsigned long)call testTimer.getNow(),TOS_NODE_ID);
   }


   event void CommandHandler.testDropData() {
      call Transport.dropNextData();
   }

   event void Transport.connectDone(socket_t fd, error_t result) {
      if (!validTestFd(fd))
         return;

      //Project 3
      if (testConnections[fd].used)
         testConnections[fd].ready = (result == SUCCESS);

      //Project 4
      if (streamConnections[fd].used && streamConnections[fd].client) {
         streamConnections[fd].ready = (result == SUCCESS);

         dbg("Project4Sockets",
               "t=%lu node=%u fd=%u CONNECT_DONE result=%s tag=%c\n",
               (unsigned long)call testTimer.getNow(),
               TOS_NODE_ID, fd,
               result == SUCCESS ? "OK" : "FAIL",
               streamConnections[fd].tag);
      }
   }
   
   event void Transport.accepted(socket_t listener, socket_t connection) {
      bool pause = validTestFd(listener) &&
                  testConnections[listener].pauseReads;
      //Project 4 connections will be accepted by the echo application
      if (validTestFd(listener) && streamListeners[listener]) {
         dbg("Project4Sockets",
            "t=%lu node=%u listener=%u connection=%u READY_FOR_ACCEPT\n",
            (unsigned long)call testTimer.getNow(),
            TOS_NODE_ID, listener, connection);
         return;
      }
      if (!validTestFd(connection))
         return;

      memset(&testConnections[connection], 0, sizeof(TestConnection));

      testConnections[connection].used = TRUE;
      testConnections[connection].ready = TRUE;

      //pause reading for 25 seconds during the zero-window test
      if (pause) {
         testConnections[connection].readAfter =
               call testTimer.getNow() + 25000UL;

         dbg("Project3TGen",
               "t=%lu node=%u fd=%u TEST_READ_PAUSE until=%lu\n",
               (unsigned long)call testTimer.getNow(),
               TOS_NODE_ID,
               connection,
               (unsigned long)testConnections[connection].readAfter);
      }
   }

   event void Transport.acknowledged(socket_t fd,uint16_t count) {
      if(!validTestFd(fd) || !testConnections[fd].used) return;
      testConnections[fd].acked+=count;
      dbg("Project3TGen","t=%lu node=%u fd=%u ACKED total=%u\n",(unsigned long)call testTimer.getNow(),TOS_NODE_ID,fd,testConnections[fd].acked);
   }

   event void Transport.closed(socket_t fd, error_t result) {
    TestConnection *c;
    StreamConnection *s;

    if (!validTestFd(fd))
        return;

    //Project 4: connection finished closing
    if (streamConnections[fd].used) {
        s = &streamConnections[fd];

        dbg("Project4Sockets",
            "t=%lu node=%u fd=%u STREAM_CLOSED role=%s tag=%c result=%s\n",
            (unsigned long)call testTimer.getNow(),
            TOS_NODE_ID, fd,
            s->client ? "CLIENT" : "SERVER",
            s->tag,
            result == SUCCESS ? "OK" : "FAIL");

        //Clear our application state for possible socket reuse
        memset(s, 0, sizeof(StreamConnection));
        return;
    }

    //Project 3: preserve existing behavior
    if (!testConnections[fd].used)
        return;

    c = &testConnections[fd];

    dbg("Project3TGen",
        "t=%lu node=%u fd=%u APP_FINAL result=%s accepted=%u acked=%u consumed=%u mismatches=%u\n",
        (unsigned long)call testTimer.getNow(),
        TOS_NODE_ID, fd,
        result == SUCCESS ? "OK" : "FAIL",
        c->accepted, c->acked,
        c->consumed, c->mismatches);

    c->used = FALSE;
}

   uint8_t streamByte(uint8_t tag, uint16_t offset, uint16_t length) {
      if (offset == 0)
         return tag;

      if (offset == length - 1)
         return '\n';

      return 'a' + ((offset - 1) % 26);
   }

   event void testTimer.fired() {
      socket_t fd, connection;
      uint8_t bytes[16];        // Existing Project 3 buffer
      uint8_t streamBytes[31];  // Project 4 client buffer

      uint16_t n, i, remaining;
      uint16_t requested;
      TestConnection *c;
      StreamConnection *stream;
      char text[17];

      //Project 4: accept completed stream connections
      for (fd = 1; fd <= MAX_NUM_OF_SOCKETS; fd++) {
         if (!streamListeners[fd])
               continue;

         connection = call Transport.accept(fd);

         if (connection == 0)
               continue;

         memset(&streamConnections[connection], 0,
                  sizeof(StreamConnection));

         streamConnections[connection].used = TRUE;
         streamConnections[connection].ready = TRUE;

         dbg("Project4Sockets",
               "t=%lu node=%u fd=%u ACCEPT listener=%u\n",
               (unsigned long)call testTimer.getNow(),
               TOS_NODE_ID, connection, fd);
      }


      //Project 4: send, read, and echo text
      for (fd = 1; fd <= MAX_NUM_OF_SOCKETS; fd++) {
         stream = &streamConnections[fd];

         if (!stream->used || !stream->ready)
            continue;

         if (stream->client) {
            if (!stream->started || stream->finished)
                  continue;

            //send the next part of the message
            if (stream->sent < stream->messageLength) {
               remaining = stream->messageLength - stream->sent;

               requested = remaining > sizeof(streamBytes)
                  ? sizeof(streamBytes) : remaining;

               // Generate only the next bytes belonging to this connection.
               for (i = 0; i < requested; i++) {
                  streamBytes[i] = streamByte(
                        stream->tag,
                        stream->sent + i,
                        stream->messageLength);
               }

               // Transport may accept fewer bytes than requested.
               n = call Transport.write(fd, streamBytes, requested);

               // Advance only by the accepted byte count.
               stream->sent += n;

               if (n > 0 && n < requested) {
                  dbg("Project4App",
                        "t=%lu node=%u fd=%u PARTIAL_WRITE tag=%c requested=%u accepted=%u\n",
                        (unsigned long)call testTimer.getNow(),
                        TOS_NODE_ID,
                        fd,
                        stream->tag,
                        requested,
                        n);
               }
            }

            //read the echo while still sending
            n = call Transport.read(fd, streamBytes, 7);

            if (n) {
               for (i = 0; i < n; i++) {
                  if (streamBytes[i] != streamByte(
                     stream->tag,
                     stream->received + i,
                     stream->messageLength))
                     stream->mismatches++;
               }

               stream->received += n;

               if (stream->received >= stream->messageLength) {
                  stream->finished = TRUE;

                  dbg("Project4App",
                     "t=%lu node=%u fd=%u ECHO_%s tag=%c bytes=%u mismatches=%u message=%u\n",
                     (unsigned long)call testTimer.getNow(),
                     TOS_NODE_ID, fd,
                     stream->received == stream->messageLength &&
                     stream->sent == stream->messageLength &&
                     stream->mismatches == 0 ? "OK" : "FAIL",
                     stream->tag,
                     stream->received,
                     stream->mismatches,
                     stream->messageNumber);
               }
            }
         }

         else {
            //first send any echo bytes still pending
            if (stream->pendingSent < stream->pendingCount) {
               n = call Transport.write(
                  fd,
                  &stream->pending[stream->pendingSent],
                  stream->pendingCount - stream->pendingSent);

               stream->pendingSent += n;
               stream->sent += n;
            }

            //only read more when the pending echo is handled
            if (!stream->paused && stream->pendingSent == stream->pendingCount) {
                  stream->pendingCount = 0;
                  stream->pendingSent = 0;

                  n = call Transport.read(
                     fd, stream->pending, sizeof(stream->pending));

                  if (n) {
                     if (stream->received == 0)
                        stream->tag = stream->pending[0];

                     stream->received += n;
                     stream->pendingCount = n;

                     // Track newline-delimited messages on this socket.
                  for (i = 0; i < n; i++) {

                     // The first byte of each message identifies its tag.
                     if (stream->lineBytes == 0)
                        stream->tag = stream->pending[i];

                     stream->lineBytes++;

                     if (stream->pending[i] == '\n') {
                        dbg("Project4App",
                              "t=%lu node=%u fd=%u SERVER_LINE_COMPLETE tag=%c bytes=%u\n",
                              (unsigned long)call testTimer.getNow(),
                              TOS_NODE_ID,
                              fd,
                              stream->tag,
                              stream->lineBytes);

                        stream->lineBytes = 0;
                     }
                  }

                     //print received text without treating it as a C string
                     memcpy(text, stream->pending, n);
                     text[n] = '\0';

                     dbg("Project4App",
                        "t=%lu node=%u fd=%u SERVER_READ tag=%c count=%u text=\"%s\"\n",
                        (unsigned long)call testTimer.getNow(),
                        TOS_NODE_ID, fd, stream->tag, n, text);
                  }
            }
         }
      }


      //Project 3: test generator and consumer
      for (fd = 1; fd <= MAX_NUM_OF_SOCKETS; fd++) {
         c = &testConnections[fd];

         if (!c->used || !c->ready)
               continue;

         if (c->producer && c->accepted < c->target) {
               remaining = c->target - c->accepted;
               n = remaining > sizeof(bytes) ? sizeof(bytes) : remaining;

               for (i = 0; i < n; i++)
                  bytes[i] = (uint8_t)(c->accepted + i);

               n = call Transport.write(fd, bytes, n);
               c->accepted += n;

               if (n)
                  dbg("Project3TGen",
                     "t=%lu node=%u fd=%u ACCEPTED total=%u\n",
                     (unsigned long)call testTimer.getNow(),
                     TOS_NODE_ID, fd, c->accepted);
         }

         //Project 3: wait before reading during the zero-window test
         if (!c->producer && c->readAfter != 0) {
               if ((int32_t)(call testTimer.getNow() - c->readAfter) < 0)
                  continue;

               dbg("Project3TGen",
                  "t=%lu node=%u fd=%u TEST_READ_RESUME\n",
                  (unsigned long)call testTimer.getNow(),
                  TOS_NODE_ID, fd);

               c->readAfter = 0;
         }

         n = call Transport.read(fd, bytes, sizeof(bytes));

         if (n) {
               for (i = 0; i < n; i++) {
                  if (bytes[i] != (uint8_t)(c->consumed + i))
                     c->mismatches++;
               }

               c->consumed += n;

               dbg("Project3TGen",
                  "t=%lu node=%u fd=%u CONSUMED chunk=%u total=%u mismatches=%u\n",
                  (unsigned long)call testTimer.getNow(),
                  TOS_NODE_ID, fd, n, c->consumed, c->mismatches);
         }
      }
   }
}