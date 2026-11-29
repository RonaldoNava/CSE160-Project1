interface CommandHandler{
   // Events
   event void ping(uint16_t destination, uint8_t *payload);
   event void printNeighbors();
   event void printRouteTable();
   event void printLinkState();
   event void printDistanceVector();
   event void setTestServer(uint8_t port);

   event void setTestClient(uint16_t server, uint8_t srcPort, uint8_t destPort,uint16_t total);
   event void clientClose(uint16_t server ,uint8_t srcPort, uint8_t destPort);
   event void testDropData();
   event void setAppServer();
   event void setAppClient();
   event void streamServer(uint8_t port);
   event void streamClient(uint8_t localPort, uint16_t server,
                           uint8_t serverPort, uint8_t tag);
   event void streamStart(uint8_t localPort);
   event void streamReadControl(uint8_t fd, uint8_t paused);
   event void streamClose(uint8_t localPort);
}
