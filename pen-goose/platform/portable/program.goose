// External tools use the packaged player's PATH and a direct argument
// vector. No command interpreter processes the game name or any path.
import std;
import os;
import transport;

fn find_tool(name:const u8[:], out:u8[>..]&) -> bool {
    var path:u8[>..]=[];
    if !host_env("PATH",path) { return false; }
    for part in split(path,PATH_SEPARATOR) {
        if part.len==0 { continue; }
        let folder=if PATH_SEPARATOR==59 && part.len>=2 && part[0]==34 && part[part.len-1]==34 {
            part[1..part.len-1]
        } else { part };
        let file=str(folder,"/",name,PROGRAM_SUFFIX);
        if file_exists(file) && canonical(file,out) { return true; }
    }
    return false;
}
