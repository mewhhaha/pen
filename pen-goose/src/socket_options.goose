// Linux socket ABI. Protocol addresses always use 2 or 10.
const IP6: i32 = 10;
const ADDRESS_LENGTH_FIRST: bool = false;
const SOCKET_LEVEL: i32 = 1;
const REUSE_ADDRESS: i32 = 2;
const SEND_TIMEOUT: i32 = 21;
const RECEIVE_TIMEOUT: i32 = 20;
const NONBLOCK: i32 = 64;
const NO_SIGPIPE: i32 = 16384;
const DEFER_ACCEPT: i32 = 9;
