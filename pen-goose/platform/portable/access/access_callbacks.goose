// Only activation and update are guaranteed to run on the window thread.
// Coalesce activation requests on its queue. An action can arrive on
// a system thread, so use only fixed storage and the thread-safe SDL
// event queue there. SDL transfers ownership to the window thread.
extern "libSDL2-2.0.so.0" {
    fn SDL_PushEvent(event: u64&) -> i32;
}
extern "libaccesskit.so" {
    fn accesskit_action_request_free(request: u64);
    fn accesskit_tree_update_with_capacity_and_focus(capacity: u64,focus: u64) -> u64;
    fn accesskit_tree_update_set_tree_info(update: u64,info: u64);
    fn accesskit_tree_info_new(root_id: u64) -> u64;
    fn accesskit_node_new(role: u8) -> u64;
    fn accesskit_tree_update_push_node(update: u64,id: u64,node: u64);
}

export fn pen_access_init() { qlimit<u64>(1); }

export fn pen_access_poll() -> u64 {
    let request,ok = qpoll<u64>();
    if !ok { return 0; }
    return request;
}

export fn pen_access_start(code: u64) -> u64 {
    // Supply a real window immediately, even before the first game picture.
    let update = accesskit_tree_update_with_capacity_and_focus(1,1);
    accesskit_tree_update_set_tree_info(update,accesskit_tree_info_new(1));
    accesskit_tree_update_push_node(update,1,accesskit_node_new(133));
    let _ = qput(1 as u64);
    return update;
}

export fn pen_access_action(request: u64,code: u64) {
    var event: u64[7] = [code,0,request,0,0,0,0];
    if SDL_PushEvent(event[0]) != 1 { accesskit_action_request_free(request); }
}

// update_if_active calls this factory synchronously on the window thread.
export fn pen_access_update(update: u64) -> u64 { return update; }
