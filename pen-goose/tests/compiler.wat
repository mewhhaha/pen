;; Identity compiler for a language whose source is already guest Wasm.
;; A plain core reactor can compile without starting a native process.
(module
  (import "pen:plugin/files@0.4.0" "read" (func $read (param i32 i32 i32)))
  (import "pen:plugin/files@0.4.0" "exists" (func $exists (param i32 i32) (result i32)))
  (import "pen:plugin/files@0.4.0" "is-file" (func $file (param i32 i32) (result i32)))
  (import "pen:plugin/files@0.4.0" "canonical" (func $canonical (param i32 i32 i32)))
  (import "pen:plugin/files@0.4.0" "read-directory" (func $list (param i32 i32 i32)))
  (import "pen:plugin/log@0.4.0" "write" (func $log (param i32 i32 i32)))
  (import "pen:plugin/process@0.4.0" "[method]child.error-tail" (func $tail (param i32 i32)))
  (import "pen:plugin/process@0.4.0" "spawn" (func $spawn (param i32 i32 i32 i32 i32 i32 i32)))
  (import "pen:plugin/process@0.4.0" "[method]child.write" (func $send (param i32 i32 i32 i32)))
  (import "pen:plugin/process@0.4.0" "[method]child.read" (func $receive (param i32 i32 i32 i32 i32)))
  (import "pen:plugin/process@0.4.0" "[method]child.close-input" (func $close (param i32)))
  (import "pen:plugin/process@0.4.0" "[method]child.wait" (func $wait (param i32 i32 i32 i32)))
  (import "pen:plugin/process@0.4.0" "[resource-drop]child" (func $drop (param i32)))
  (memory (export "memory") 128)
  (global $next (mut i32) (i32.const 8192))
  (global $path (mut i32) (i32.const 0))
  (global $len (mut i32) (i32.const 0))
  (global $released (mut i32) (i32.const 0))
  (global $testing (mut i32) (i32.const 0))
  ;; Exercise the process transport with two independent echo programs.
  (data (i32.const 640) "echo")
  (data (i32.const 744) "absent")
  (data (i32.const 752) "LANGUAGE_MODE")
  (data (i32.const 768) "one=two")
  (data (i32.const 776) "-u")
  (func $denied
    i32.const 744 i32.const 6 i32.const 0 i32.const 0 i32.const 0 i32.const 0 i32.const 656 call $spawn
    i32.const 656 i32.load8_u i32.const 1 i32.ne if unreachable end
    i32.const 664 i32.load i32.eqz if unreachable end)
  (func $echo (param $byte i32) (result i32) (local $handle i32)
    i32.const 1024 i32.const 776 i32.store
    i32.const 1028 i32.const 2 i32.store
    i32.const 1032 i32.const 752 i32.store
    i32.const 1036 i32.const 13 i32.store
    i32.const 1040 i32.const 768 i32.store
    i32.const 1044 i32.const 7 i32.store
    i32.const 640 i32.const 4 i32.const 1024 i32.const 1 i32.const 1032 i32.const 1 i32.const 656 call $spawn
    i32.const 656 i32.load8_u if
      i32.const 2 i32.const 660 i32.load i32.const 664 i32.load call $log
      unreachable
    end
    i32.const 660 i32.load local.set $handle
    i32.const 672 local.get $byte i32.store8
    local.get $handle i32.const 672 i32.const 1 i32.const 688 call $send
    i32.const 688 i32.load8_u if unreachable end
    local.get $handle)
  (func $check_echo (param $handle i32) (param $byte i32)
    ;; Read one short reply with stdin open and another with max=0.
    local.get $handle i32.const 64 i32.const 0 local.get $byte select i32.const 1 i32.const 2000 i32.const 704 call $receive
    i32.const 704 i32.load8_u if unreachable end
    i32.const 712 i32.load i32.const 1 i32.ne if unreachable end
    i32.const 708 i32.load i32.load8_u local.get $byte i32.ne if unreachable end
    local.get $handle call $close
    ;; Even an empty write must return err after closing input.
    local.get $handle i32.const 672 local.get $byte i32.eqz i32.const 688 call $send
    i32.const 688 i32.load8_u i32.const 1 i32.ne if unreachable end
    i32.const 696 i32.load i32.const 19 i32.ne if unreachable end
    local.get $handle i32.const 1 i32.const 2000 i32.const 720 call $wait
    i32.const 720 i32.load8_u i32.eqz if unreachable end
    i32.const 724 i32.load if unreachable end
    local.get $handle i32.const 728 call $tail
    i32.const 732 i32.load if
      ;; The test helper emits a non-UTF-8 byte. Expect U+FFFD.
      i32.const 732 i32.load i32.const 3 i32.ne if unreachable end
      i32.const 728 i32.load i32.load16_u i32.const 0xbfef i32.ne if unreachable end
      i32.const 728 i32.load i32.load8_u offset=2 i32.const 0xbd i32.ne if unreachable end
    end
    local.get $handle call $drop)
  (data (i32.const 480) "spec_")
  (data (i32.const 496) "overlay")
  (func (export "pen:plugin/tests@0.4.0#find")
    (param i32 i32 i32 i32 i32 i32 i32 i32 i32 i32 i32) (result i32)
    ;; A selected file supplies the test driver. Without operands, the
    ;; game entry is also the module under test.
    local.get 7 if
      local.get 6 i32.load local.set 2
      local.get 6 i32.load offset=4 local.set 3
    end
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
    ;; Tables following variable-length strings need the requested alignment.
    global.get $next local.get 2 i32.add i32.const 1 i32.sub
    i32.const 0 local.get 2 i32.sub i32.and global.set $next
    global.get $next
    global.get $next local.get 3 i32.add global.set $next)
  (func (export "pen:plugin/compiler@0.4.0#[static]session.open")
    (param i32 i32 i32 i32 i32 i32) (result i32)
    ;; Discovery and earlier sessions must not leave globals or memory behind.
    global.get $testing global.get $released i32.or if unreachable end
    i32.const 480 i32.load i32.const 0x63657073 i32.ne if unreachable end
    ;; The host prepends "testMode" to the test compiler settings.
    local.get 5 i32.const 12 i32.ge_u if
      local.get 4 i64.load offset=2 i64.const 0x65646f4d74736574 i64.eq global.set $testing
    end
    ;; A nonempty settings object enables the two-child check.
    local.get 5 i32.const 2 i32.gt_u if
      call $denied
      i32.const 0 call $echo
      i32.const 255 call $echo
      i32.const 255 call $check_echo
      i32.const 0 call $check_echo
    end
    i32.const 4096 local.get 2 local.get 3 memory.copy
    i32.const 4096 global.set $path local.get 3 global.set $len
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
    ;; A one-byte source asks for a rejected build, recoverable on edit.
    i32.const 136 i32.load i32.const 1 i32.eq if
      i32.const 800 i32.const 1 i32.store8 offset=4
      i32.const 808 i32.const 832 i32.store
      i32.const 812 i32.const 1 i32.store
      i32.const 864 i32.const 496 i32.store
      i32.const 868 i32.const 7 i32.store
      i32.const 800 return
    end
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
    i32.const 8192 i32.const 0 global.get $next i32.const 8192 i32.sub memory.fill
    i32.const 8192 global.set $next
    i32.const 1 global.set $released)
  (func (export "pen:plugin/compiler@0.4.0#[method]session.watched") (param i32) (result i32)
    i32.const 928 i32.const 944 i32.store
    i32.const 932 i32.const 1 i32.store
    i32.const 944 global.get $path i32.store
    i32.const 948 global.get $len i32.store
    i32.const 928)
  (func (export "cabi_post_pen:plugin/compiler@0.4.0#[method]session.watched") (param i32)
    i32.const 928 i32.const 0 i32.const 24 memory.fill)
  (func (export "pen:plugin/compiler@0.4.0#[method]session.close") (param i32) (result i32)
    global.get $released i32.eqz if unreachable end
    i32.const 64)
  (func (export "cabi_post_pen:plugin/compiler@0.4.0#[method]session.close") (param i32)))
