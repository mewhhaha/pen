;; A language-independent canonical ABI reactor. Use all three arguments
;; as generated contents, then erase them at post-return.
(module
  (memory (export "memory") 8)
  (global $next (mut i32) (i32.const 2048))
  (func (export "cabi_realloc") (param i32 i32 i32 i32) (result i32)
    ;; A U32 packet can follow an odd number of UTF-8 bytes.
    global.get $next local.get 2 i32.add i32.const 1 i32.sub
    i32.const 0 local.get 2 i32.sub i32.and global.set $next
    global.get $next
    global.get $next local.get 3 i32.add global.set $next)
  (data (i32.const 4) "\20\00\00\00\03\00\00\00\50\00\00\00\01\00\00\00")
  (data (i32.const 32) "\80\00\00\00\0a\00\00\00")
  (data (i32.const 48) "\90\00\00\00\0e\00\00\00")
  (data (i32.const 64) "\a0\00\00\00\0c\00\00\00")
  (data (i32.const 80) "\b0\00\00\00\07\00\00\00")
  (data (i32.const 128) "gen/schema")
  (data (i32.const 144) "gen/extensions")
  (data (i32.const 160) "gen/settings")
  (data (i32.const 176) "gen/old")
  (func (export "pen:plugin/codegen@0.4.0#generate") (param i32 i32 i32 i32 i32 i32) (result i32)
    i32.const 40 local.get 0 i32.store i32.const 44 local.get 1 i32.store
    i32.const 56 local.get 2 i32.store i32.const 60 local.get 3 i32.store
    i32.const 72 local.get 4 i32.store i32.const 76 local.get 5 i32.store
    i32.const 0)
  (func (export "cabi_post_pen:plugin/codegen@0.4.0#generate") (param i32)
    i32.const 0 i32.const 0 global.get $next memory.fill))
