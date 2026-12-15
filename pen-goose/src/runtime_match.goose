// The player and CLI carry separate role tags followed by a digest of
// the same Goose sources and launcher protocols. Inspect the file header
// before publication. A supplied player is never executed by the builder.
import binary;
import std;
import os;

fn arm_target(target: const u8[:]) -> bool {
    return target == "aarch64-unknown-linux-gnu" || target == "aarch64-unknown-linux-musl";
}

const WINDOWS_X64: const u8[:] = "x86_64-pc-windows-gnu";
const MAC_ARM64: const u8[:] = "aarch64-apple-darwin";
const MAC_X64: const u8[:] = "x86_64-apple-darwin";

fn cross_player(target: const u8[:]) -> const u8[:] {
    if target == WINDOWS_X64 { return "windows/player.exe"; }
    if target == MAC_ARM64 { return "macos-arm64/player"; }
    if target == MAC_X64 { return "macos-x64/player"; }
    return "";
}

fn native_target(image: const u8[:], library: bool) -> const u8[:] {
    if image.len < 64 { return ""; }
    if image[..2] == "MZ" {
        let pe = binary::u32le(image,60) as i64;
        if pe < 64 || pe > image.len-26 || binary::u32le(image,pe) != 0x4550 ||
           binary::u16le(image,pe+24) != 0x20b { return ""; }
        let flags = binary::u16le(image,pe+22);
        if (flags & 2) == 0 || ((flags & 0x2000) != 0) != library { return ""; }
        if binary::u16le(image,pe+4) == 0x8664 { return WINDOWS_X64; }
    }
    if binary::u32le(image,0) == 0xfeedfacf {
        let kind = binary::u32le(image,12);
        if (library && kind != 6) || (!library && kind != 2) { return ""; }
        let cpu = binary::u32le(image,4);
        if cpu == 0x01000007 { return MAC_X64; }
        if cpu == 0x0100000c { return MAC_ARM64; }
    }
    return "";
}

// The PE and Mach-O linkers include the role tag in read-only data.
// Search the linked image so platform signatures remain valid.
fn native_stamp(cli: const u8[:], image: const u8[:], role: const u8[:]) -> bool {
    return has_stamp(image,str("pen-goose-",role,"-v1:",cli[cli.len-64..]));
}

fn has_stamp(image: const u8[:], tag: const u8[:]) -> bool {
    if tag.len == 0 { return false; }
    // A linked image can exceed 180 MiB. Skip over runs that cannot
    // contain the tail byte rather than comparing at each offset.
    var step: i64[256] = [0;256];
    for i in 256 { step[i] = tag.len; }
    for i in tag.len-1 { step[tag[i] as i64] = tag.len-1-i; }
    var end = tag.len;
    while end <= image.len {
        let last = image[end-1];
        if last == tag[tag.len-1] && image[end-tag.len..end] == tag[..] { return true; }
        end += step[last as i64];
    }
    return false;
}

// Read just the header and the trailing Linux role tag. The bounded
// file API returns zero at EOF. Find the size within ustar's 33-bit range.
fn image_header(path: const u8[:], image: u8[>..]&) -> i64 {
    let count = read_file(path,0,65536,image);
    if count < 65536 { return count; }
    var lo: i64 = count;
    var hi: i64 = 8589934592;
    var probe: u8[>..] = [];
    while lo < hi {
        let middle = lo+(hi-lo)/2;
        probe.clear();
        let n = read_file(path,middle,1,probe);
        if n < 0 { return -1; }
        if n == 0 { hi = middle; } else { lo = middle+1; }
    }
    if lo == 8589934592 || read_file(path,lo-128,128,image) != 128 { return -1; }
    return lo;
}

fn player_match(cli: const u8[:], player: const u8[:], target: const u8[:]) -> bool {
    let host_mark = "pen-goose-cli-v1:";
    let mark = "pen-goose-player-v1:";
    if cli.len < 64+host_mark.len || cli[cli.len-64-host_mark.len..cli.len-64] != host_mark {
        write_stderr("build: missing Goose CLI compatibility mark, rebuild with pen-goose/build.sh\n");
        return false;
    }
    let platform = native_target(player,false);
    if platform.len > 0 {
        if target.len > 0 && target != platform {
            write_stderr(str("build: --target ",target," does not match the ",platform," player\n"));
            return false;
        }
        return true;
    }
    if player.len < 64+mark.len || player[player.len-64-mark.len..player.len-64] != mark {
        write_stderr("build: missing Goose player compatibility mark, rebuild with pen-goose/build.sh\n");
        return false;
    }
    if cli[cli.len-64..] != player[player.len-64..] {
        write_stderr("build: incompatible Goose player, build the CLI and player from the same sources\n");
        return false;
    }
    if binary::u32le(player,0) != 0x464c457f || player[4] != 2 || player[5] != 1 ||
       binary::u16le(player,16) != 2 {
        write_stderr("build: expected a 64-bit Linux ELF player\n"); return false;
    }
    let arch = binary::u16le(player,18);
    if arch != binary::u16le(cli,18) && !(arch == 183 && arm_target(target)) {
        write_stderr("build: player and its host devices must target the same architecture\n");
        return false;
    }
    if target.len > 0 {
        let valid = (arch == 62 && (target == "x86_64-unknown-linux-gnu" || target == "x86_64-unknown-linux-musl")) ||
                    (arch == 183 && arm_target(target));
        if !valid { write_stderr(str("build: --target ",target," does not match the Linux player\n")); return false; }
    }
    return true;
}
