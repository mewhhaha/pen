// Embedded before linking so the packager can inspect signed Mach-O and
// PE images without modifying or executing them.
import os;
import std;

let player_version = embed_file("version.txt");

fn display_build() {
    if arg_count()!=2 { return; }
    var word:u8[>..]=[];
    arg(1,word);
    if word[..]=="--version" { print(player_version); exit(0); }
}
