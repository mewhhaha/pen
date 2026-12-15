;; Session 2 fixture. The test appends the kernel manifest and fills the
;; initial handshake and render packet in the data section.
(module
  (import "squid:host/1" "call_array_f32_array_f32"
    (func $exchange (param externref i32) (result i32)))
  EXTRA_DECLARATIONS
  (memory (export "squid:memory") 2)
  (func (export "squid:allocate") (param i32) (result i32) i32.const 32768)
  (func (export "squid:reset") (param i32) (result i32) i32.const 0)
  (func (export "squid:finish_invocation") (result i32) FINISH)
  (global $delta (mut f32) (f32.const 0))
  (func (export "prepare") (param i32) (result i32)
    (global.set $delta (f32.add (f32.load offset=4 (local.get 0))
                                (f32.load offset=8 (local.get 0)))) i32.const 0)
  (func (export "clear") (param i32) (result i32) (global.set $delta (f32.const 0)) i32.const 0)
  (func (export "add") (param i32) (result i32)
    (f32.store offset=4 (local.get 0)
      (f32.add (f32.load offset=4 (local.get 0)) (global.get $delta)))
    (local.get 0))
  (func (export "main") (param externref)
    (local $reply i32) (local $op f32) (local $seen i32)
    (local $frames i32)
    (local.set $reply (i32.const 4))
    (loop $next
      (local.set $op (f32.load offset=8
        (call $exchange (local.get 0) (local.get $reply))))
      (if (f32.eq (local.get $op) (f32.const 0)) (then return))
      ;; Installing a context in the game instance would leak into simulation.
      (if (f32.ne (global.get $delta) (f32.const 0)) (then unreachable))
      (i32.store (i32.const 32) (i32.const 1))
      (f32.store (i32.const 36) (local.get $op))
      (local.set $reply (select (i32.const 64) (i32.const 32)
        (f32.eq (local.get $op) (f32.const 2))))
      (if (f32.eq (local.get $op) (f32.const 4)) (then (local.set $seen (i32.const 1))))
      ;; The validation frame before the recording must carry SessionStarted.
      (if (i32.and (i32.eqz (local.get $seen)) (f32.eq (local.get $op) (f32.const 2)))
        (then
          (if (f32.ne (f32.load (i32.const 32800)) (f32.const 27)) (then unreachable))
          (local.set $reply (i32.const 16384))
          (local.set $seen (i32.const 1))))
      (if (f32.eq (local.get $op) (f32.const 2))
        (then
          (local.set $frames (i32.add (local.get $frames) (i32.const 1)))
          LIVE_TICK
          (if (i32.eq (local.get $frames) (i32.const 3)) (then SECOND_LIVE_FRAME))))
      br $next))
  (data (i32.const 4) "HANDSHAKE")
  (data (i32.const 16384) "STARTUP")
  (data (i32.const 64) "FRAME"))
