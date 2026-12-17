// The file suffix and device capability share one bit per compressed
// family. Every adapter and the software renderer can use plain RGBA.
import std;

const KTX_BC: u32 = 1;
const KTX_ASTC: u32 = 2;
const KTX_ETC: u32 = 4;
const KTX_FAMILIES: u32[4] = [KTX_BC,KTX_ASTC,KTX_ETC,0];
const KTX_SUFFIX: const u8[:][4] = [".bc7.ktx2",".astc.ktx2",".etc2.ktx2",".rgba.ktx2"];

fn ktx_base(name: const u8[:]) -> bool {
    if !ends_with(name,".ktx2") { return false; }
    for suffix in KTX_SUFFIX {
        if ends_with(name,suffix) && name.len > suffix.len && name[name.len-suffix.len-1] != '/' { return false; }
    }
    return true;
}

fn ktx_family(vk: u32) -> u32 {
    if vk == 145 || vk == 146 { return KTX_BC; }
    if vk == 151 || vk == 152 { return KTX_ETC; }
    if vk == 157 || vk == 158 { return KTX_ASTC; }
    return 0;
}
