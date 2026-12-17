import std;
import os;
import transport;

extern "kernel32.dll" {
    fn open_library(name:const u8&) -> u64 = "LoadLibraryA";
    fn dlsym(module:u64, name:const u8&) -> u64 = "GetProcAddress";
    fn dlclose(module:u64) -> i32 = "FreeLibrary";
}
fn dlopen(name:const u8&, mode:i32) -> u64 { return open_library(name); }

fn workshop_temp(directory:u8[:]) -> i64 {
    var tmp:u8[>..]=[];
    if !env("TEMP",tmp) || tmp.len==0 { return 0; }
    let path=str(tmp,"/pen-workshop-",random_seed());
    var file:u16[>..]=[];
    if path.len>=directory.len || !wide(path,file) || CreateDirectoryW(file[0],0)==0 { return 0; }
    for i in path.len { directory[i]=path[i]; }
    directory[path.len]=0;
    return path.len;
}

// Steamworks packs Workshop result fields to eight bytes.
const WORKSHOP_ITEM_OFFSET:i64 = 8;
const WORKSHOP_CREATE_SIZE:i32 = 24;
const WORKSHOP_SUBSCRIPTION_SIZE:i32 = 16;
