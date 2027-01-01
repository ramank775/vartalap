//! The payloads' Rust types, from the same .proto files as the Dart ones.
fn main() {
    let dir = "../../../../docs/proto";
    let files = ["v3-chat-payload", "v3-server-event-payload", "v3-envelope"];
    let files = files.map(|name| format!("{dir}/{name}.proto"));
    prost_build::compile_protos(&files, &[dir]).unwrap();
}
