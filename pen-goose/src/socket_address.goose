// Keep the device protocol independent of the OS sockaddr layout.
import socket_options;
import socket_api;

fn address_family(wire:i32) -> i32 {
    return if wire == 2 { 2 } else { IP6 };
}

fn socket_address(host:const u8[:], wire:i32, port:u32, addr:u8[:]) -> bool {
    let family = address_family(wire);
    if ADDRESS_LENGTH_FIRST {
        addr[0] = if wire == 2 { 16 } else { 28 };
        addr[1] = family as u8;
    } else { addr[0] = family as u8; }
    addr[2] = (port>>8) as u8;
    addr[3] = (port&255) as u8;
    let offset = if wire == 2 { 4 } else { 8 };
    return inet_pton(family,host[0],addr[offset]) == 1;
}
