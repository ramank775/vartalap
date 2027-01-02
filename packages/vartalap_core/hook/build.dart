/// Builds rust/ into the Android app as `libvartalap_core.so`, one for each
/// kind of phone. Needs cargo (rustup brings what rust-toolchain.toml names),
/// protoc, and for the TLS library cmake and libclang. For any other target there
/// is none: the tests build their own.
library;

import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';

void main(List<String> args) => build(args, (input, output) async {
      if (!input.config.buildCodeAssets) return;
      final code = input.config.code;
      if (code.targetOS != OS.android) return;
      final (target, clang) = switch (code.targetArchitecture) {
        Architecture.arm64 => (
            'aarch64-linux-android',
            'aarch64-linux-android'
          ),
        Architecture.arm => (
            'armv7-linux-androideabi',
            'armv7a-linux-androideabi'
          ),
        Architecture.x64 => ('x86_64-linux-android', 'x86_64-linux-android'),
        final other => throw UnsupportedError('No Rust core for $other'),
      };
      final rust = input.packageRoot.resolve('rust/');
      final tools = code.cCompiler ??
          (throw StateError('No Android NDK found, which the Rust core needs'));
      final cc = tools.compiler
          .resolve('$clang${code.android.targetNdkApi}-clang')
          .toFilePath();

      // The app's own libsqlite3.so is there when this is loaded, not when it
      // is linked: this stands in for it. A function missing from the list
      // fails the link; one missing from the app's, scripts/core_gate.sh.
      final stub = Directory.fromUri(input.outputDirectory.resolve('sqlite/'));
      await stub.create(recursive: true);
      final symbols = File.fromUri(rust.resolve('sqlite.symbols'));
      final source = File('${stub.path}stub.c');
      await source.writeAsString([
        for (final name in await symbols.readAsLines())
          if (name.isNotEmpty) 'void $name(void) {}\n',
      ].join());
      await _run(cc, [
        '-shared',
        '-Wl,-soname,libsqlite3.so',
        '-o',
        '${stub.path}libsqlite3.so',
        source.path,
      ]);

      final home = Platform.environment['CARGO_HOME'] ??
          '${Platform.environment['HOME']}/.cargo';
      final name = target.replaceAll('-', '_');
      // no one's folders in the app, and the same file from any of them
      final paths = '-ffile-prefix-map=$home=/cargo '
          '-ffile-prefix-map=${input.packageRoot.toFilePath()}=/core/';
      // <ndk>/toolchains/llvm/prebuilt/<host>/bin/clang
      final ndk = tools.compiler.resolve('../../../../..').toFilePath();
      await _run(
        'cargo',
        ['build', '--locked', '--release', '--lib', '-p', 'vartalap']
            .followedBy(['--target', target]).toList(),
        workingDirectory: rust.toFilePath(),
        environment: {
          'CARGO_TARGET_${name.toUpperCase()}_LINKER': cc,
          // not CC_$name: the TLS library's cmake would take it, and it has to
          // find the NDK's own
          'CC': cc,
          'AR_$name': tools.archiver.toFilePath(),
          'SQLITE3_LIB_DIR': stub.path,
          // the TLS library (boring-sys) is C and C++, built by cmake; what it
          // uses of the C++ library goes into ours
          'ANDROID_NDK_HOME': ndk,
          'CFLAGS_$name': paths,
          'CXXFLAGS_$name': paths,
          'BORING_BSSL_RUST_CPPLIB': 'c++_static',
          'CARGO_ENCODED_RUSTFLAGS': [
            '-Clink-arg=-Wl,-z,defs',
            '-Clink-arg=-lc++abi',
            '--remap-path-prefix=$home=/cargo',
            '--remap-path-prefix=${input.packageRoot.toFilePath()}=/core/',
          ].join('\x1f'),
        },
      );
      output.assets.code.add(CodeAsset(
        package: input.packageName,
        name: 'core',
        linkMode: DynamicLoadingBundled(),
        file: rust.resolve('target/$target/release/libvartalap_core.so'),
      ));
      output.dependencies.addAll([
        symbols.uri,
        rust.resolve('Cargo.toml'),
        rust.resolve('Cargo.lock'),
        rust.resolve('rust-toolchain.toml'),
        for (final folder in [
          for (final crate in ['core', 'crypto', 'net', 'vartalap'])
            rust.resolve(crate),
          input.packageRoot.resolve('../../docs/proto'),
        ])
          for (final file
              in Directory.fromUri(folder).listSync(recursive: true))
            if (file is File) file.uri,
      ]);
    });

Future<void> _run(String program, List<String> args,
    {String? workingDirectory, Map<String, String>? environment}) async {
  final result = await Process.run(program, args,
      workingDirectory: workingDirectory, environment: environment);
  if (result.exitCode != 0) {
    throw ProcessException(
        program, args, '${result.stdout}\n${result.stderr}', result.exitCode);
  }
}
