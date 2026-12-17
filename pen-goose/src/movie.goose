// An accepted picture and the corresponding mix share a simulation tick.
// The launcher owns the encoder and keeps the pipe open between writes.
import std;
import os;
import protocol;
import mixer;

root struct Movie {
    frames: i64 = 0,
    samples: i64 = 0,
    pipe: u8[>..] = [],
    audio: u8[>..] = [],
    failed: u8[>..] = [],
    pcm: u8[>..] = [],
}

fn movie_frame(movie: Movie&, mix: Mixer&, work: const u8[:], width: i64, height: i64, fps: f64, mute: bool,
               codec: bool, rgba: const u8[:], assets: const u8[:], catalog: const Catalog&,
               packet: const f32[:], layout: const PacketLayout&) -> bool {
    if movie.frames == 0 {
        format(movie.pipe,work,"/rgba");
        format(movie.audio,work,"/audio");
        format(movie.failed,work,"/failed");
        mix.opus_available = codec;
        if !append_file(movie.pipe,str(width,"x",height," ",fps,"\n")) { return false; }
    }
    if rgba.len != width*height*4 || file_exists(movie.failed) || !append_file(movie.pipe,rgba) { return false; }
    movie.frames += 1;
    if mute { return true; }
    // Round the cumulative deadline. At fractional rates independently
    // rounding each tick would slowly shift the soundtrack out of sync.
    let sample_time = movie.frames as f64 * 48000.0 / fps + 0.5;
    if sample_time >= 9223372036854775808.0 { return false; }
    let due = sample_time as! i64;
    mix_schedule(mix,assets,catalog,packet,layout) { raw, start, dst => false };
    if mix.missing_codec { return false; }
    // Slow-motion captures can require many seconds of audio per picture.
    while movie.samples < due {
        let n = if due-movie.samples < 48000 { due-movie.samples } else { 48000 };
        mix_samples(mix,n,movie.pcm) { raw, start, dst => false };
        if !append_file(movie.audio,movie.pcm) || file_exists(movie.failed) { return false; }
        movie.samples += n;
    }
    return true;
}
