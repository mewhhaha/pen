// Darwin uses a length byte before sa_family and a different IPv6 family.
const IP6: i32 = 30;
const ADDRESS_LENGTH_FIRST: bool = true;
const SOCKET_LEVEL: i32 = 0xffff;
const REUSE_ADDRESS: i32 = 4;
const SEND_TIMEOUT: i32 = 0x1005;
const RECEIVE_TIMEOUT: i32 = 0x1006;
const NONBLOCK: i32 = 0x80;
const NO_SIGPIPE: i32 = 0x80000;
const DEFER_ACCEPT: i32 = 0;
