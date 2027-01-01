//! The envelope's Rust types, from the same .proto file as the Dart ones.
fn main() {
    let dir = "../../../../docs/proto";
    prost_build::compile_protos(&[format!("{dir}/v3-envelope.proto")], &[dir]).unwrap();
}
