/// golden_path_test.dart once more, with the phone sending by way of the Rust
/// core, as the app does on Android.
library vartalap.golden_path_rust_test;

import 'golden_path_test.dart';

void main() => goldenPath(rust: true);
