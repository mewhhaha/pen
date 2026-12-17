;; A standalone Pen generator with WASI Preview 2 imports. No files are
;; generated. The input schema is ignored, but its storage remains live
;; across the host's nested allocations for random bytes and poll results.
(module
  (import "wasi:sockets/instance-network@0.2.12" "instance-network" (func $net (result i32)))
  (import "wasi:sockets/network@0.2.12" "[resource-drop]network" (func $release-net (param i32)))
  (import "wasi:sockets/ip-name-lookup@0.2.12" "resolve-addresses" (func $lookup (param i32 i32 i32 i32)))
  (import "wasi:sockets/tcp-create-socket@0.2.12" "create-tcp-socket" (func $tcp (param i32 i32)))
  (import "wasi:sockets/udp-create-socket@0.2.12" "create-udp-socket" (func $udp (param i32 i32)))
  (import "wasi:filesystem/preopens@0.2.12" "get-directories" (func $dirs (param i32)))
  (import "wasi:cli/stdin@0.2.12" "get-stdin" (func $in (result i32)))
  (import "wasi:cli/terminal-stdout@0.2.12" "get-terminal-stdout" (func $terminal (param i32)))
  (import "wasi:io/streams@0.2.12" "[method]input-stream.subscribe" (func $subscribe (param i32) (result i32)))
  (import "wasi:io/streams@0.2.12" "[method]input-stream.skip" (func $skip (param i32 i64 i32)))
  (import "wasi:io/streams@0.2.12" "[method]input-stream.blocking-skip" (func $blocking-skip (param i32 i64 i32)))
  (import "wasi:io/streams@0.2.12" "[resource-drop]input-stream" (func $close (param i32)))
  (import "wasi:io/streams@0.2.12" "[method]output-stream.splice" (func $splice (param i32 i32 i64 i32)))
  (import "wasi:io/streams@0.2.12" "[method]output-stream.blocking-splice" (func $blocking-splice (param i32 i32 i64 i32)))
  (import "wasi:io/streams@0.2.12" "[method]output-stream.write-zeroes" (func $zero (param i32 i64 i32)))
  (import "wasi:io/streams@0.2.12" "[method]output-stream.blocking-write-zeroes-and-flush" (func $blocking-zero (param i32 i64 i32)))
  (import "wasi:cli/stdout@0.2.0" "get-stdout" (func $out (result i32)))
  (import "wasi:cli/stderr@0.2.0" "get-stderr" (func $err (result i32)))
  (import "wasi:cli/environment@0.2.0" "get-environment" (func $env (param i32)))
  (import "wasi:io/streams@0.2.0" "[method]output-stream.write" (func $write (param i32 i32 i32 i32)))
  (import "wasi:io/streams@0.2.0" "[method]output-stream.check-write" (func $check (param i32 i32)))
  (import "wasi:io/streams@0.2.0" "[resource-drop]output-stream" (func $drop (param i32)))
  (import "wasi:clocks/monotonic-clock@0.2.0" "now" (func $now (result i64)))
  (import "wasi:clocks/monotonic-clock@0.2.0" "subscribe-duration" (func $after (param i64) (result i32)))
  (import "wasi:clocks/wall-clock@0.2.0" "now" (func $wall (param i32)))
  (import "wasi:io/poll@0.2.0" "poll" (func $poll (param i32 i32 i32)))
  (import "wasi:io/poll@0.2.0" "[method]pollable.block" (func $block (param i32)))
  (import "wasi:io/poll@0.2.0" "[resource-drop]pollable" (func $release (param i32)))
  (import "wasi:random/random@0.2.0" "get-random-bytes" (func $bytes (param i64 i32)))
  (import "wasi:random/insecure-seed@0.2.0" "insecure-seed" (func $seed (param i32)))
  (memory (export "memory") 8)
  (global $next (mut i32) (i32.const 2048))
  (func (export "cabi_realloc") (param i32 i32 i32 i32) (result i32)
    global.get $next
    global.get $next local.get 3 i32.add i32.const 7 i32.add i32.const -8 i32.and global.set $next)
  (data (i32.const 544) "\f0\9f\92\0a")
  (data (i32.const 560) "localhost")
  (func $socket-error (param $code i32)
    i32.const 80 i32.load8_u i32.const 1 i32.ne if unreachable end
    i32.const 84 i32.load8_u local.get $code i32.ne if unreachable end
    i32.const 80 i64.const -1 i64.store)
  (func $closed
    i32.const 80 i32.load8_u i32.const 1 i32.ne if unreachable end
    i32.const 88 i32.load8_u i32.const 1 i32.ne if unreachable end
    i32.const 80 i64.const -1 i64.store
    i32.const 88 i64.const -1 i64.store)
  (data (i32.const 512) "first \ce\bb\0d\0asecond\0a")
  (func (export "pen:plugin/codegen@0.4.0#generate") (param i32 i32 i32 i32 i32 i32) (result i32)
    (local $a i32) (local $b i32) (local $start i64)
    (local $input i32) (local $subscription i32)
    (local $network i32)
    ;; Even localhost returns permanent-resolver-failure. Both address
    ;; families return access-denied without constructing a host socket.
    call $net local.set $network
    local.get $network i32.const 560 i32.const 9 i32.const 80 call $lookup
    i32.const 20 call $socket-error
    i32.const 0 i32.const 80 call $tcp i32.const 1 call $socket-error
    i32.const 1 i32.const 80 call $udp i32.const 1 call $socket-error
    local.get $network call $release-net
    ;; No WASI directory grants or terminal, even with a checkout.
    i32.const 80 i64.const -1 i64.store
    i32.const 80 call $dirs
    i32.const 84 i32.load if unreachable end
    i32.const 80 i32.const 1 i32.store8
    i32.const 80 call $terminal
    i32.const 80 i32.load8_u if unreachable end
    ;; No inherited variables. Read both parts of the seed twice.
    i32.const 80 i64.const -1 i64.store
    i32.const 80 call $env
    i32.const 84 i32.load if unreachable end
    i32.const 80 call $seed
    i32.const 96 call $seed
    i32.const 80 i64.load i32.const 96 i64.load i64.ne if unreachable end
    i32.const 88 i64.load i32.const 104 i64.load i64.ne if unreachable end
    i64.const 64 i32.const 80 call $bytes
    i32.const 84 i32.load i32.const 64 i32.ne if unreachable end
    i32.const 80 i32.load local.get 0 local.get 1 i32.add i32.lt_u if unreachable end
    ;; Complete a stderr line while the stdout line is still partial.
    call $out local.set $a
    call $err local.set $b
    local.get $a i32.const 80 call $check
    i32.const 88 i64.load i64.const 65536 i64.ne if unreachable end
    local.get $a i32.const 512 i32.const 7 i32.const 80 call $write
    local.get $b i32.const 522 i32.const 7 i32.const 80 call $write
    local.get $a i32.const 519 i32.const 3 i32.const 80 call $write
    ;; Same results as the wasip2 Rust component. Empty splices bypass
    ;; closed input, while skip always calls the input stream.
    call $in local.tee $input call $subscribe local.set $subscription
    local.get $subscription call $block
    local.get $subscription call $release
    local.get $input i64.const 0 i32.const 80 call $skip call $closed
    local.get $input i64.const 8 i32.const 80 call $blocking-skip call $closed
    local.get $a local.get $input i64.const 4 i32.const 80 call $splice call $closed
    local.get $a local.get $input i64.const 0 i32.const 80 call $blocking-splice
    i32.const 80 i32.load8_u if unreachable end
    i32.const 88 i64.load i64.eqz i32.eqz if unreachable end
    local.get $input call $close
    local.get $a i64.const 2 i32.const 80 call $zero
    local.get $a i64.const 3 i32.const 80 call $blocking-zero
    local.get $a i32.const 544 i32.const 4 i32.const 80 call $write
    local.get $a call $drop
    local.get $b call $drop
    ;; Index 1 is due first. The longer timer must not hold up the call.
    i32.const 96 call $wall
    i32.const 96 i64.load i64.eqz if unreachable end
    i32.const 64 i64.const 60000000000 call $after i32.store
    call $now local.set $start
    i32.const 68 i64.const 5000000 call $after i32.store
    i32.const 64 i32.const 2 i32.const 80 call $poll
    call $now local.get $start i64.sub i64.const 5000000 i64.lt_u if unreachable end
    i32.const 84 i32.load i32.const 1 i32.ne if unreachable end
    i32.const 80 i32.load i32.load i32.const 1 i32.ne if unreachable end
    i32.const 68 i32.load call $block
    i32.const 68 i32.load call $release
    i32.const 64 i32.load call $release
    i32.const 0))
