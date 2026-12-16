// The CLI hands the tools a value for each completed plugin build. The
// standalone player can display the same log without loading a compiler.
struct BuildReport {
    elapsed_ns: i64 = -1,
    changed: bool = false,
}
