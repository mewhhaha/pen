;; Identity compiler for a language whose source is already guest Wasm.
;; A plain core reactor can compile without starting a native process.
(module
  (import "pen:plugin/files@0.4.0" "read" (func $read (param i32 i32 i32)))
  (import "pen:plugin/files@0.4.0" "exists" (func $exists (param i32 i32) (result i32)))
  (import "pen:plugin/files@0.4.0" "is-file" (func $file (param i32 i32) (result i32)))
  (import "pen:plugin/files@0.4.0" "canonical" (func $canonical (param i32 i32 i32)))
  (import "pen:plugin/files@0.4.0" "read-directory" (func $list (param i32 i32 i32)))
  (memory (export "memory") 128)
  (global $next (mut i32) (i32.const 2048))
  (global $path (mut i32) (i32.const 0))
  (global $len (mut i32) (i32.const 0))
  (global $released (mut i32) (i32.const 0))
  (global $testing (mut i32) (i32.const 0))
  (data (i32.const 480) "spec_")
  (data (i32.const 496) "overlay")
  (func (export "pen:plugin/tests@0.4.0#find")
    (param i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32) (result i32)
    ;; One checks module, with the supplied entry as both source and entry.
    i32.const 260 i32.const 288 i32.store
    i32.const 264 i32.const 1 i32.store
    i32.const 288 local.get 2 i32.store
    i32.const 292 local.get 3 i32.store
    i32.const 296 i32.const 288 i64.load i64.store
    i32.const 304 i32.const 384 i32.store
    i32.const 308 i32.const 1 i32.store
    i32.const 312 i32.const 480 i32.store
    i32.const 316 i32.const 5 i32.store
    i32.const 384 i32.const 288 i64.load i64.store
    i32.const 392 i32.const 1 i32.store8
    i32.const 396 i32.const 496 i32.store
    i32.const 400 i32.const 7 i32.store
    i32.const 256)
  (func (export "cabi_post_pen:plugin/tests@0.4.0#find") (param i32)
    i32.const 1 global.set $testing
    i32.const 256 i32.const 0 i32.const 256 memory.fill)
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
    (local $dir i32) (local $size i32) (local $first i32)
    local.get 0 i32.const 17 i32.ne if unreachable end
    global.get $testing if
      ;; The host must have copied the overlay before post-return.
      local.get 2 i32.const 1 i32.ne if unreachable end
      local.get 1 i32.load8_u offset=8 i32.eqz if unreachable end
      local.get 1 i32.load offset=16 i32.const 7 i32.ne if unreachable end
      local.get 1 i32.load offset=12 i32.load i32.const 0x7265766f i32.ne if unreachable end
    end
    global.get $path global.get $len i32.const 128 call $read
    i32.const 128 i32.load8_u if i32.const 128 return end
    ;; An absolute path in the source imports the first file by sorted name.
    i32.const 132 i32.load local.set $dir
    i32.const 136 i32.load local.set $size
    local.get $size if
      local.get $dir i32.load8_u i32.const 47 i32.eq if
        local.get $dir local.get $size i32.const 160 call $canonical
        local.get $dir local.get $size call $exists i32.eqz if
          i32.const 160 i32.load8_u i32.eqz if unreachable end
          i32.const 160 return
        end
        local.get $dir local.get $size call $file if unreachable end
        i32.const 160 i32.load8_u if i32.const 160 return end
        i32.const 164 i32.load local.set $dir
        i32.const 168 i32.load local.set $size
        local.get $dir local.get $size i32.const 192 call $list
        i32.const 192 i32.load8_u if i32.const 192 return end
        i32.const 200 i32.load i32.eqz if unreachable end
        i32.const 196 i32.load local.set $first
        i32.const 1048576 local.get $dir local.get $size memory.copy
        i32.const 1048576 local.get $size i32.add i32.const 47 i32.store8
        local.get $size i32.const 1 i32.add local.set $size
        i32.const 1048576 local.get $size i32.add
        local.get $first i32.load local.get $first i32.load offset=4 memory.copy
        local.get $size local.get $first i32.load offset=4 i32.add local.set $size
        i32.const 1048576 local.get $size call $file i32.eqz if unreachable end
        i32.const 1048576 local.get $size i32.const 128 call $read
        i32.const 128 i32.load8_u if i32.const 128 return end
      end
    end
    i32.const 40 i32.const 132 i64.load i64.store
    i32.const 32)
  (func (export "cabi_post_pen:plugin/compiler@0.4.0#[method]session.build") (param i32)
    i32.const 2048 i32.const 0 global.get $next i32.const 2048 i32.sub memory.fill
    i32.const 1 global.set $released)
  (func (export "pen:plugin/compiler@0.4.0#[method]session.close") (param i32) (result i32)
    global.get $released i32.eqz if unreachable end
    i32.const 64)
  (func (export "cabi_post_pen:plugin/compiler@0.4.0#[method]session.close") (param i32)))
