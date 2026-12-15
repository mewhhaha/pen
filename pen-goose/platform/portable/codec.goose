// The Goose player supplies one header followed by complete RGBA frames.
// Keep the encoder's stdin open across frames. Audio uses the exact mix
// and sample deadlines in movie.goose, including for a fractional rate.
import std;
import os;
import transport;

root struct Recording {
    tool:u8[>..]=[],
    dest:u8[>..]=[],
    work:u8[>..]=[],
    pipe:u8[>..]=[],
    video:u8[>..]=[],
    audio:u8[>..]=[],
    final_file:u8[>..]=[],
    encoder:Connection=Connection {},
    running:bool=false,
    webm:bool=false,
}
var recording=Recording {};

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

fn select_recording(path:const u8[:]) {
    if path.len==0 || recording.dest.len!=0 ||
       (!ends_with(path,".mp4") && !ends_with(path,".mkv") && !ends_with(path,".webm")) {
        write_stderr("--record expects one .mp4, .mkv or .webm path\n");
        exit(2);
    }
    if !find_tool("ffmpeg",recording.tool) { write_stderr("recording needs ffmpeg on PATH\n"); exit(1); }
    recording.webm=ends_with(path,".webm");
    recording.dest.append(path);
    if PATH_SEPARATOR==59 {
        for i in recording.dest.len { if recording.dest[i]==92 { recording.dest[i]='/'; } }
    }
}

fn recording_work(out:u8[>..]&) -> bool {
    if recording.dest.len==0 { return false; }
    if recording.work.len==0 {
        let path=recording.dest[..];
        let last=rfind(path,"/");
        let dir=if last<0 { "." } else { path[..last+1] };
        for c,i in dir {
            if c=='/' && i>0 && !is_dir(dir[..i+1]) && !make_dir(dir[..i+1]) { return false; }
        }
        var parent:u8[>..]=[];
        if !canonical(dir,parent) || !temporary_folder(parent,recording.work) { return false; }
        let ext=path[rfind(path,".")..];
        format(recording.pipe,recording.work,"/rgba");
        format(recording.video,recording.work,"/video",ext);
        format(recording.audio,recording.work,"/audio");
        format(recording.final_file,recording.work,"/mixed",ext);
    }
    out.append(recording.work);
    return true;
}

fn recording_append(path:const u8[:], data:const u8[:]) -> bool {
    if recording.pipe.len==0 || path!=recording.pipe[..] { return append_file(path,data); }
    if recording.running { return device_write(recording.encoder,data); }
    let size,fps,ok=split_once(trim(data),' ');
    if !ok || size.len==0 || fps.len==0 { return false; }
    let prefix:const u8[:][18]=["-y","-loglevel","error","-nostdin","-f","rawvideo","-pix_fmt","rgba",
        "-video_size",size,"-framerate",fps,"-i","pipe:0","-vf","pad=ceil(iw/2)*2:ceil(ih/2)*2","-c:v",
        if recording.webm { "libvpx-vp9" } else { "libx264" }];
    let h264:const u8[:][4]=["-preset","medium","-crf","18"];
    let vp9:const u8[:][8]=["-crf","30","-b:v","0","-row-mt","1","-deadline","good"];
    var words:const u8[:][>..]=[];
    words.append(prefix);
    if recording.webm { words.append(vp9); } else { words.append(h264); }
    words.push("-pix_fmt"); words.push("yuv420p"); words.push(recording.video);
    recording.running=open_command(recording.encoder,recording.tool,words);
    return recording.running;
}

fn recording_mix() -> bool {
    let words:const u8[:][21]=["-y","-loglevel","error","-nostdin","-i",recording.video,"-f","f32le",
        "-ar","48000","-ac","2","-i",recording.audio,"-c:v","copy","-c:a",
        if recording.webm { "libopus" } else { "aac" },"-b:a","192k",recording.final_file];
    var muxer=Connection {};
    return open_command(muxer,recording.tool,words) && close_device(muxer,0xffffffff)==0;
}

fn finish_recording(status:i64) -> i64 {
    if recording.work.len==0 { return status; }
    var finished=recording.running && close_device(recording.encoder,0xffffffff)==0 && status==0;
    if finished {
        // All temporary files are beside the destination, so publication is
        // a single rename and a failed recording leaves an old movie intact.
        if file_exists(recording.audio) {
            finished=recording_mix() && rename_file(recording.final_file,recording.dest);
        } else { finished=rename_file(recording.video,recording.dest); }
    }
    let _=delete_file(recording.video);
    let _=delete_file(recording.audio);
    let _=delete_file(recording.final_file);
    let _=delete_dir(recording.work);
    if status!=0 { return status; }
    if !finished { write_stderr("could not encode recording\n"); return 1; }
    write_stderr(str("recorded ",recording.dest,"\n"));
    return 0;
}
