// The player and CLI carry separate role tags followed by a digest of
// the same Goose sources and launcher protocols. Inspect the ELF bytes
// before publication. A supplied player is never executed by the builder.
import binary;
import std;
import os;

fn arm_target(target: const u8[:]) -> bool {
    return target == "aarch64-unknown-linux-gnu" || target == "aarch64-unknown-linux-musl";
}

fn player_match(cli: const u8[:], player: const u8[:], target: const u8[:]) -> bool {
    let host_mark = "pen-goose-cli-v1:";
    let mark = "pen-goose-player-v1:";
    if player.len < 64+mark.len || cli.len < 64+host_mark.len ||
       player[player.len-64-mark.len..player.len-64] != mark ||
       cli[cli.len-64-host_mark.len..cli.len-64] != host_mark {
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
