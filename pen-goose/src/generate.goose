// Bootstrap just sync-protocol goose without importing the generated packet module.
import std;
import os;
import codegen;

fn main() {
    var schema: u8[>..] = [];
    var out: u8[>..] = [];
    arg(1, schema);
    arg(2, out);
    exit(run_codegen(schema, out, false));
}
