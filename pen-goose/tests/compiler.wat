;; Identity compiler for a language whose source is already guest Wasm.
;; A plain core reactor can compile without starting a native process.
(module
  (import "pen:plugin/files@0.4.0" "read" (func $read (param i32 i32 i32)))
  (memory (export "memory") 128)
  (global $next (mut i32) (i32.const 2048))
  (global $path (mut i32) (i32.const 0))
  (global $len (mut i32) (i32.const 0))
  (global $released (mut i32) (i32.const 0))
  (func (export "cabi_realloc") (param i32 i32 i32 i32) (result i32)
    global.get $next
    global.get $next local.get 3 i32.add global.set $next)
  (func (export "pen:plugin/compiler@0.4.0#[static]session.open")
    (param i32 i32 i32 i32 i32 i32) (result i32)
    local.get 2 global.set $path local.get 3 global.set $len
    i32.const 4 i32.const 17 i32.store i32.const 0)
  (func (export "cabi_post_pen:plugin/compiler@0.4.0#[static]session.open") (param i32))
  (func (export "pen:plugin/compiler@0.4.0#[method]session.build")
    (param i32 i32 i32) (result i32)
    local.get 0 i32.const 17 i32.ne if unreachable end
    global.get $path global.get $len i32.const 128 call $read
    i32.const 128 i32.load8_u if i32.const 128 return end
    i32.const 40 i32.const 132 i64.load i64.store
    i32.const 32)
  (func (export "cabi_post_pen:plugin/compiler@0.4.0#[method]session.build") (param i32)
    i32.const 2048 i32.const 0 global.get $next i32.const 2048 i32.sub memory.fill
    i32.const 1 global.set $released)
  (func (export "pen:plugin/compiler@0.4.0#[method]session.close") (param i32) (result i32)
    global.get $released i32.eqz if unreachable end
    i32.const 64)
  (func (export "cabi_post_pen:plugin/compiler@0.4.0#[method]session.close") (param i32)))
