// Pure-Dart build tool for pre-build steps: SDK/patch application, version
// metadata generation, and symmetric restore.
//
// Design principle (mirrors upstream #1510 discussion): never try to export
// environment variables from Dart (impossible); version/metadata is written to
// files (pili_release.json) and read via --dart-define-from-file, and optional
// CI hints are appended to $GITHUB_ENV *file*, which the Actions runner reads.
//
// OOP layout — domain concepts are encapsulated into classes; the task
// subcommands are thin orchestrators on top:
//
//   Runner         process execution + [ok]/Error logging
//   FlutterSdk     SDK root resolution + git ops (reset/cherry-pick/revert/apply)
//   PubCache       pub cache root + hosted/<registry>/ package find/delete
//   PatchesMatrix  declarative matrix in patches.json (keys/file/meta/hash);
//                  each patch carries a `target` (sdk|pub|project) so
//                  distribution is data-driven, no group names are hardcoded
//   PatchState     .dart_tool/.patch_state.json read/write
//
// Entry:
//
//   dart run lib/scripts/pre_build.dart apply-patches  --platform linux
//   dart run lib/scripts/pre_build.dart gen-build-info --platform linux [--tag vX] [--ci]
//   dart run lib/scripts/pre_build.dart restore-patches
//
// Patch matrix: lib/scripts/patches.json (declarative source of truth).

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

const String _patchJson = 'lib/scripts/patches.json';
const String _stateFileRel = '.dart_tool/.patch_state.json';
const String _piliReleaseJson = 'pili_release.json';

/// Absolute path of this git repo root (parent of lib/scripts).
final String projectRoot = Directory.current.absolute.path;

// ---------------------------------------------------------------------------
// misc top-level helpers
// ---------------------------------------------------------------------------

String? _realpath(String p) {
  try {
    final r = Process.runSync('realpath', [p]);
    if (r.exitCode == 0) return (r.stdout as String).trim();
  } catch (_) {}
  return null;
}

// ---------------------------------------------------------------------------
// Runner: subprocess execution with uniform diagnostics
// ---------------------------------------------------------------------------

/// Executes external commands and reports `[ok]` / `Error:` lines to stderr.
class Runner {
  final String logTo;
  Runner({this.logTo = 'stderr'});

  IOSink get _out => logTo == 'stdout' ? stdout : stderr;

  void ok(String msg) => _out.writeln('[ok] $msg applied');
  void info(String msg) => _out.writeln(msg);
  void warnLine(String msg) => _out.writeln('Warning: $msg');
  Never error(String msg) {
    _out.writeln('Error: $msg');
    exit(1);
  }

  Future<ProcessResult> run(String cwd, List<String> cmd) {
    return Process.run(cmd.first, cmd.sublist(1), workingDirectory: cwd,
        stdoutEncoding: utf8, stderrEncoding: utf8);
  }
}

// ---------------------------------------------------------------------------
// FlutterSdk: locate SDK + git operations against it
// ---------------------------------------------------------------------------

final Runner _r = Runner();

class FlutterSdk {
  final String root;
  FlutterSdk._(this.root);

  static FlutterSdk resolve() {
    final env = Platform.environment['FLUTTER_ROOT'];
    if (env != null && env.isNotEmpty) return FlutterSdk._(env);
    final link = File('$projectRoot/.fvm/flutter_sdk');
    if (link.existsSync() &&
        (link.statSync().type == FileSystemEntityType.link ||
            link.statSync().type == FileSystemEntityType.file)) {
      final rp = _realpath(link.absolute.path);
      if (rp != null) return FlutterSdk._(rp);
    }
    throw StateError('cannot locate Flutter SDK');
  }

  Future<String> head() async =>
      ((await _r.run(root, ['git', 'rev-parse', 'HEAD'])).stdout as String)
          .trim();

  Future<void> configureIdentity() async {
    await _r.run(root, ['git', 'config', 'user.name', 'ci']);
    await _r.run(root, ['git', 'config', 'user.email', 'example@example.com']);
  }

  Future<void> resetHard({String? to}) async {
    final args = to == null
        ? ['git', 'reset', '--hard', 'HEAD']
        : ['git', 'reset', '--hard', to];
    final r = await _r.run(root, args);
    if (r.exitCode != 0) {
      _r.error('git reset --hard failed\n${r.stderr}');
    }
  }

  Future<void> applyPatch(String patchAbs, {String label = '',
      bool reverse = false}) async {
    final args = <String>['git', 'apply'];
    if (reverse) args.add('-R');
    args.add(patchAbs);
    final r = await _r.run(root, args);
    if (r.exitCode == 0) {
      _r.ok(label);
    } else {
      _r.error('failed to $label apply $patchAbs\n${r.stderr}');
    }
  }

  /// Cherry-pick the given hash out of the SDK history. On failure the working
  /// tree is restored to HEAD.
  Future<void> cherryPick(String hash, [String label = '']) async {
    await _r.run(root, ['git', 'stash']);
    final cp = await _r.run(root, ['git', 'cherry-pick', hash, '--no-edit']);
    if (cp.exitCode == 0) {
      await _r.run(root, ['git', 'reset', '--soft', 'HEAD~1']);
      _r.info('cherry-pick ${hash.substring(0, 9)} ($label) applied');
      await _r.run(root, ['git', 'stash', 'pop']);
    } else {
      await _r.run(root, ['git', 'reset', '--hard', 'HEAD']);
      await _r.run(root, ['git', 'stash', 'pop']);
      _r.error('cherry-pick ${hash.substring(0, 9)} ($label) failed\n${cp.stderr}');
    }
  }

  /// git-revert the given hash, then squashed so only the revert changes remain.
  Future<void> revert(String hash, [String label = '']) async {
    await _r.run(root, ['git', 'stash']);
    final rv = await _r.run(root, ['git', 'revert', hash, '--no-edit']);
    if (rv.exitCode == 0) {
      await _r.run(root, ['git', 'reset', '--soft', 'HEAD~1']);
      _r.info('revert ${hash.substring(0, 9)} ($label) applied');
      await _r.run(root, ['git', 'stash', 'pop']);
    } else {
      await _r.run(root, ['git', 'reset', '--hard', 'HEAD']);
      await _r.run(root, ['git', 'stash', 'pop']);
      _r.error('revert ${hash.substring(0, 9)} ($label) failed\n${rv.stderr}');
    }
  }
}

// ---------------------------------------------------------------------------
// PubCache: cache root + hosted/<registry>/ package lookup/delete
// ---------------------------------------------------------------------------

class PubCache {
  final String root;
  PubCache._(this.root);

  static PubCache resolve(String platform) {
    final env = Platform.environment['PUB_CACHE'];
    if (env != null && env.isNotEmpty) return PubCache._(env);
    if (platform == 'windows') {
      final la = Platform.environment['LOCALAPPDATA'];
      if (la != null && la.isNotEmpty) return PubCache._('$la/Pub/Cache');
      return PubCache._('${Platform.environment['HOME'] ?? ''}/AppData/Local/Pub/Cache');
    }
    return PubCache._('${Platform.environment['HOME'] ?? ''}/.pub-cache');
  }

  Directory _hosted() => Directory('$root/hosted');

  Iterable<Directory> _registries() {
    final hosted = _hosted();
    if (!hosted.existsSync()) return const [];
    return hosted.listSync(followLinks: false).whereType<Directory>();
  }

  /// Latest matching directory under the pub cache, searching every
  /// `hosted/<registry>/` subdir (e.g. `pub.dev` or China mirror
  /// `pub.flutter-io.cn`). Returns null when absent.
  Directory? findPackage(String prefix) {
    Directory? best;
    for (final reg in _registries()) {
      for (final d in reg
          .listSync(followLinks: false)
          .whereType<Directory>()) {
        final name = d.path.split('/').last;
        if (name.startsWith(prefix) &&
            (best == null || d.path.compareTo(best.path) > 0)) {
          if (d.existsSync()) best = d;
        }
      }
    }
    return best;
  }

  /// Delete every cached copy of [prefixes] across all hosted registries, so
  /// the next `flutter pub get` re-downloads a pristine copy.
  void deletePackages(List<String> prefixes) {
    for (final reg in _registries()) {
      for (final d in reg
          .listSync(followLinks: false)
          .whereType<Directory>()) {
        final name = d.path.split('/').last;
        if (prefixes.any(name.startsWith)) {
          d.deleteSync(recursive: true);
          _r.info('Removed cached $name: ${d.path}');
        }
      }
    }
  }
}

// ---------------------------------------------------------------------------
// PatchesMatrix: declarative matrix in patches.json
// ---------------------------------------------------------------------------

class PatchesMatrix {
  final Map<String, dynamic> data;

  PatchesMatrix._(this.data);

  static PatchesMatrix load() =>
      PatchesMatrix._(jsonDecode(File('$projectRoot/$_patchJson')
          .readAsStringSync()) as Map<String, dynamic>);

  Map<String, dynamic> meta(String id) =>
      (data['patches'][id] as Map<String, dynamic>?) ?? {};

  String fileFor(String id) => meta(id)['file'] as String? ?? '';

  String hashFor(String id) => meta(id)['hash'] as String? ?? id;

  String? issueFor(String id) => meta(id)['issue_link'] as String?;

  /// Distribution target: `sdk`, `pub` or `project` (data-driven, replaces
  /// hardcoded group names so new groups need no script change).
  String targetFor(String id) => meta(id)['target'] as String? ?? 'sdk';

  /// Target pub package (e.g. `material_ui`) for a `pub` patch.
  String packageFor(String id) => meta(id)['package'] as String? ?? '';

  /// Every patch key selected for [platform], merging `common` first and then
  /// every platform group (any group name) in order, de-duplicated. This is
  /// the single aggregation point for all of the SDK / pub / project patches;
  /// downstream code filters by [targetFor].
  List<String> allKeysFor(String platform) {
    final out = <String>[];
    final common = data['platform']['common'];
    void addFrom(dynamic node) {
      if (node == null) return;
      if (node is List) {
        for (final v in node) {
          out.add(v as String);
        }
        return;
      }
      if (node is Map) {
        for (final v in node.values) {
          if (v is List) {
            for (final e in v) {
              out.add(e as String);
            }
          }
        }
      }
    }

    addFrom(common);
    final pl = data['platform'][platform];
    if (pl is Map) addFrom(pl);
    final seen = <String>{};
    return out.where(seen.add).toList();
  }

  /// Keys of the given kind for [platform], merging `common` first.
  List<String> keysFor(String platform, {required String kind}) {
    final out = <String>[];
    final common = data['platform']['common'];
    if (common != null && common[kind] != null) {
      out.addAll((common[kind] as List).cast<String>());
    }
    final pl = data['platform'][platform];
    if (pl != null && pl[kind] != null) {
      out.addAll((pl[kind] as List).cast<String>());
    }
    return out;
  }

  String? engineVersionKey(String platform) =>
      data['platform']?[platform]?['engine_version']?['key'];

  /// Every `.patch` file under lib/scripts, sorted.
  List<String> allPatchFiles() {
    final pool = <String>[];
    void walk(Directory d) {
      if (!d.existsSync()) return;
      for (final e in d.listSync(followLinks: false)) {
        if (e is Directory) {
          walk(e);
        } else if (e is File && e.path.endsWith('.patch')) {
          pool.add(e.path);
        }
      }
    }

    walk(Directory('$projectRoot/lib/scripts'));
    pool.sort();
    return pool;
  }

  /// Deterministic hash covering patches.json + all patch file contents.
  Future<String> hash() async {
    final configPath = '$projectRoot/$_patchJson';
    final tmp = await Directory.systemTemp.createTemp('pili_patch_hash');
    try {
      // git hash-object of config + every .patch, sorted, then sha256sum of the
      // concatenated lines.
      final hashes = <String>[];
      final rc = await _r.run(projectRoot, ['git', 'hash-object', configPath]);
      if (rc.exitCode == 0) hashes.add((rc.stdout as String).trim());

      for (final f in allPatchFiles()) {
        final r = await _r.run(projectRoot, ['git', 'hash-object', f]);
        if (r.exitCode == 0) hashes.add((r.stdout as String).trim());
      }
      hashes.sort();

      final list = '${tmp.path}/blobs.txt';
      File(list).writeAsStringSync('${hashes.join('\n')}\n');
      final s = await _r.run(
          tmp.path, ['sh', '-c', "sha256sum \"\$1\" | cut -d' ' -f1", 'x', list]);
      if (s.exitCode == 0) {
        final out = (s.stdout as String).trim();
        if (out.isNotEmpty) return out;
      }
      throw StateError('cannot compute patches hash');
    } finally {
      try {
        await tmp.delete(recursive: true);
      } catch (_) {}
    }
  }
}

// ---------------------------------------------------------------------------
// PatchState: .dart_tool/.patch_state.json read/write
// ---------------------------------------------------------------------------

class PatchState {
  final File _file = File('$projectRoot/$_stateFileRel');

  Map<String, dynamic> read() {
    if (!_file.existsSync()) return {};
    try {
      return jsonDecode(_file.readAsStringSync()) as Map<String, dynamic>;
    } catch (_) {
      return {};
    }
  }

  void write(Map<String, dynamic> s) {
    _file.parent.createSync(recursive: true);
    _file.writeAsStringSync(
        const JsonEncoder.withIndent(' ').convert(s), flush: true);
  }

  void delete() {
    if (_file.existsSync()) _file.deleteSync();
  }
}

// ---------------------------------------------------------------------------
// Patch application primitives (normalize CRLF, byte compare)
// ---------------------------------------------------------------------------

/// Normalize CRLF -> LF so `git apply` works on files from a Windows checkout.
Future<void> normalizePatch(File f) async {
  if (!f.existsSync()) return;
  final bytes = f.readAsBytesSync();
  final out = BytesBuilder();
  for (var i = 0; i < bytes.length; i++) {
    if (bytes[i] == 13 && i + 1 < bytes.length && bytes[i + 1] == 10) {
      // drop \r, keep \n
    } else {
      out.addByte(bytes[i]);
    }
  }
  final replaced = out.takeBytes();
  if (!_bytesEqual(bytes, replaced)) {
    f.writeAsBytesSync(replaced, flush: true);
  }
}

bool _bytesEqual(List<int> a, List<int> b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

// ---------------------------------------------------------------------------
// Task: apply-patches
// ---------------------------------------------------------------------------

Future<void> applyPatches(Map<String, String> opts) async {
  final platform = opts['platform'] ?? (opts['--platform'] ?? '');
  if (platform.isEmpty) _r.error('--platform is required');

  final matrix = PatchesMatrix.load();
  final sdk = FlutterSdk.resolve();
  final state = PatchState();
  Directory('$projectRoot/.dart_tool').createSync(recursive: true);

  // State guard: already patched?
  final prevStatus = state.read()['status'] as String? ?? 'clean';
  if (prevStatus == 'patched') {
    final prev = state.read();
    final curHash = await matrix.hash();
    if (prev['platform'] == platform && prev['patches_hash'] == curHash) {
      _r.info('Patches already applied and up-to-date, skipping');
      return;
    }
    _r.error(
        'patches already applied with different config (run restore-patches first)');
  }

  // project-level patches (applied before entering Flutter SDK)
  final appliedProject = <String>[];
  for (final id in matrix.allKeysFor(platform)) {
    if (matrix.targetFor(id) != 'project') continue;
    final file = matrix.fileFor(id);
    final abs = '$projectRoot/lib/scripts/$file';
    final issue = matrix.issueFor(id);
    final r = await _r.run(projectRoot, ['git', 'apply', abs]);
    if (r.exitCode == 0) {
      _r.info('$file applied to project${issue != null ? ' ($issue)' : ''}');
      appliedProject.add(file);
    } else {
      _r.error(
          'failed to apply $file to project${issue != null ? ' ($issue)' : ''}\n${r.stderr}');
    }
  }

  // enter Flutter SDK
  final flutterHead = await sdk.head();
  await sdk.configureIdentity();
  await sdk.resetHard();

  for (final id in matrix.keysFor(platform, kind: 'picks')) {
    await sdk.cherryPick(matrix.hashFor(id), id);
  }
  for (final id in matrix.keysFor(platform, kind: 'reverts')) {
    await sdk.revert(matrix.hashFor(id), id);
  }
  for (final id in matrix.allKeysFor(platform)) {
    if (matrix.targetFor(id) != 'sdk') continue;
    final file = matrix.fileFor(id);
    final issue = matrix.issueFor(id) ?? '';
    final abs = '$projectRoot/lib/scripts/$file';
    await sdk.applyPatch(abs, label: '$file -> Flutter SDK$issue');
  }

  // engine version (optional; empty in current main)
  final engineKey = matrix.engineVersionKey(platform);
  String savedEngine = '';
  if (engineKey != null && engineKey.toString().isNotEmpty) {
    final ev = File('${sdk.root}/bin/internal/engine.version');
    if (ev.existsSync()) savedEngine = ev.readAsStringSync().trim();
    ev.writeAsStringSync(engineKey.toString());
    Directory('${sdk.root}/bin/cache').deleteSync(recursive: true);
    await _r.run(sdk.root, ['flutter', '--version']);
  }

  // material_ui / cupertino_ui pub-cache patches (dynamic, package-driven)
  final appliedPub = await applyPubPatches(platform, matrix);

  state.write({
    'status': 'patched',
    'platform': platform,
    'patches_hash': await matrix.hash(),
    'flutter_head': flutterHead,
    'engine_version': savedEngine,
    'snapshot_time': DateTime.now().millisecondsSinceEpoch ~/ 1000,
    'project_patches': appliedProject,
    'pub_packages': appliedPub,
  });
}

// ---------------------------------------------------------------------------
// material / cupertino pub-cache patches (dynamic, package-driven)
// ---------------------------------------------------------------------------

/// Apply every `target == "pub"` patch for [platform]. Packages are resolved
/// dynamically from each patch's `package` field in patches.json (e.g.
/// `material_ui`, `cupertino_ui`), so arbitrary pub packages are handled
/// without hardcoding any package name or group. Every affected package is
/// re-downloaded clean via `flutter pub get` before patching, guaranteeing a
/// pristine checkout (conflict-free reapply and symmetric restore). Returns
/// the distinct packages patched, one per entry.
Future<List<String>> applyPubPatches(String platform, PatchesMatrix matrix) async {
  // Group patch keys by package, preserving first-seen order; skip anything
  // whose target is not "pub" (so adding a new group needs no script change).
  final keysByPackage = <String, List<String>>{};
  final packageOrder = <String>[];
  for (final id in matrix.allKeysFor(platform)) {
    if (matrix.targetFor(id) != 'pub') continue;
    final pkg = matrix.packageFor(id);
    if (pkg.isEmpty) continue;
    keysByPackage.putIfAbsent(pkg, () {
      packageOrder.add(pkg);
      return <String>[];
    }).add(id);
  }
  if (packageOrder.isEmpty) return const [];

  final cache = PubCache.resolve(platform);
  final applied = <String>[];

  for (final pkg in packageOrder) {
    // Re-download a pristine copy of the package before patching.
    final existing = cache.findPackage('$pkg-');
    if (existing != null) {
      existing.deleteSync(recursive: true);
      _r.info('Removed cached $pkg: ${existing.path}');
    }
    final rc = await _r.run(projectRoot, ['flutter', 'pub', 'get']);
    if (rc.exitCode != 0 && rc.exitCode != 1) {
      _r.error('flutter pub get failed\n${rc.stderr}');
    }
    final pkgDir = cache.findPackage('$pkg-');
    if (pkgDir == null) {
      _r.error('$pkg package not found in pub cache');
    }
    for (final id in keysByPackage[pkg]!) {
      final file = matrix.fileFor(id);
      final abs = '$projectRoot/lib/scripts/$file';
      await normalizePatch(File(abs));
      await _r.run(pkgDir.path, ['git', 'apply', abs]);
      _r.ok('$file -> $pkg');
    }
    applied.add(pkg);
  }

  return applied;
}

// ---------------------------------------------------------------------------
// Task: gen-build-info (writes files, does NOT export env vars)
// ---------------------------------------------------------------------------

/// Resolve the most recent numeric git tag (e.g. `2.1.2.3`), skipping shallow
/// clones where tag history is unavailable.
String? _resolveLastTag() {
  if (File('$projectRoot/.git/shallow').existsSync()) {
    _r.warnLine('shallow clone detected, skipping tag-based versioning');
    return null;
  }
  final r = Process.runSync('git',
      ['describe', '--tags', '--abbrev=0', '--match', '[0-9]*'],
      workingDirectory: projectRoot);
  if (r.exitCode == 0) {
    final t = (r.stdout as String).trim();
    if (t.isNotEmpty) return t;
  }
  return null;
}

/// Write pili_release.json (name/code/hash/time) resolved from --tag, the most
/// recent numeric tag, or the pubspec version fallback. Never exports env vars;
/// optional CI hints are appended to the `$GITHUB_ENV` *file*.
Future<void> genBuildInfo(Map<String, String> opts) async {
  final platform = opts['platform'] ?? (opts['--platform'] ?? '');
  final ci = opts.containsKey('ci') || opts.containsKey('--ci');
  final tag = opts['tag'] ?? (opts['--tag'] ?? '');

  final p = projectRoot;
  final count = ((await _r.run(p, ['git', 'rev-list', '--count', 'HEAD']))
          .stdout as String)
      .trim();
  final head = ((await _r.run(p, ['git', 'rev-parse', 'HEAD'])).stdout as String)
      .trim();

  String versionName, baseVersion;
  if (tag.isNotEmpty) {
    versionName = tag;
    baseVersion = tag;
  } else {
    final lastTag = _resolveLastTag();
    if (lastTag != null) {
      baseVersion = lastTag;
      versionName = lastTag;
    } else {
      final pubspec = File('$p/pubspec.yaml');
      if (pubspec.existsSync()) {
        final m = RegExp(r'^\s*version:\s*([0-9.]+)').firstMatch(
            pubspec.readAsStringSync().split('\n').firstWhere(
                (l) => RegExp(r'^\s*version:').hasMatch(l),
                orElse: () => ''));
        final mv = m?.group(1);
        if (mv == null) {
          _r.error('Prebuild Error: version not found');
        } else {
          versionName = mv;
          baseVersion = mv;
          // android builds embed the short commit hash in the version name
          // so installed app metadata stays distinguishable.
          if (platform == 'android') {
            versionName = '$mv-${head.substring(0, 9)}';
          }
        }
      } else {
        _r.error('Prebuild Error: version not found');
      }
    }
  }

  if (ci && platform != 'linux') {
    final parts = baseVersion.split('.');
    var pubspecVer = '${parts[0]}.${parts[1]}.${parts[2]}';
    // normalize a 4-segment version (2.0.7.2) to a valid semver pre-release
    // suffix (2.0.7-2).
    if (parts.length > 3 && parts[3].isNotEmpty) {
      pubspecVer = '$pubspecVer-${parts[3]}';
    }
    _patchPubspecVersion(p, pubspecVer, count);
  }

  final buildTime = DateTime.now().millisecondsSinceEpoch ~/ 1000;
  final rel = {
    'pili.name': versionName,
    'pili.code': count,
    'pili.hash': head,
    'pili.time': buildTime,
  };
  File('$p/$_piliReleaseJson')
      .writeAsStringSync(const JsonEncoder.withIndent(' ').convert(rel),
      flush: true);

  final gEnv = Platform.environment['GITHUB_ENV'];
  if (gEnv != null && gEnv.isNotEmpty) {
    final f = File(gEnv);
    final s = StringBuffer()
      ..writeln('version=$versionName+$count')
      ..writeln('version_name=$versionName')
      ..writeln('version_code=$count')
      ..writeln('base_version=$baseVersion');
    f.writeAsStringSync(s.toString(), mode: FileMode.append, flush: true);
  }
}

void _patchPubspecVersion(String p, String ver, String code) {
  final path = '$p/pubspec.yaml';
  final f = File(path);
  if (!f.existsSync()) return;
  final lines = f.readAsLinesSync();
  final out = <String>[];
  var found = false;
  for (final l in lines) {
    if (!found && RegExp(r'^\s*version:\s*[0-9.]+').hasMatch(l)) {
      out.add('version: $ver+$code');
      found = true;
    } else {
      out.add(l);
    }
  }
  if (found) f.writeAsStringSync('${out.join('\n')}\n', flush: true);
}

// ---------------------------------------------------------------------------
// Task: restore-patches (symmetric un-apply)
// ---------------------------------------------------------------------------

Future<void> restorePatches() async {
  final state = PatchState().read();
  if (state.isEmpty || state['status'] != 'patched') {
    _r.warnLine('no patch state found, nothing to restore');
    return;
  }

  final sdk = FlutterSdk.resolve();
  final savedHead = state['flutter_head'] as String? ?? '';
  final savedEngine = state['engine_version'] as String? ?? '';
  final projectPatches = (state['project_patches'] as List?)?.cast<String>() ?? [];
  final platform = state['platform'] as String? ?? '';
  final pubPackages = (state['pub_packages'] as List?)?.cast<String>() ?? [];

  if (savedHead.isNotEmpty) {
    final r = await _r.run(sdk.root, ['git', 'reset', '--hard', savedHead]);
    if (r.exitCode == 0) {
      _r.info('Flutter SDK restored to ${savedHead.substring(0, 12)}');
    } else {
      _r.warnLine('failed to reset to $savedHead, resetting to HEAD');
      await sdk.resetHard();
    }
  }

  if (savedEngine.isNotEmpty) {
    final ev = File('${sdk.root}/bin/internal/engine.version');
    if (ev.existsSync()) {
      ev.writeAsStringSync(savedEngine);
      _r.info('engine.version restored');
    }
  }

  for (final file in projectPatches) {
    final abs = '$projectRoot/lib/scripts/$file';
    final r = await _r.run(projectRoot, ['git', 'apply', '-R', abs]);
    if (r.exitCode == 0) _r.info('$file reverted');
  }

  if (platform.isNotEmpty && pubPackages.isNotEmpty) {
    PubCache.resolve(platform)
        .deletePackages(pubPackages.map((p) => '$p-').toList());
  }

  PatchState().delete();

  final rel = File('$projectRoot/$_piliReleaseJson');
  if (rel.existsSync()) rel.deleteSync();
  _r.info('pili_release.json removed');
}

// ---------------------------------------------------------------------------
// CLI dispatch
// ---------------------------------------------------------------------------

Future<void> main(List<String> args) async {
  if (args.isEmpty) {
    _r.info(
        'Usage: dart run lib/scripts/pre_build.dart {apply-patches|gen-build-info|restore-patches} [--platform X] [--tag T] [--ci]');
    exit(1);
  }

  final sub = args.first;
  final rest = args.sublist(1);
  final opts = <String, String>{};
  for (var i = 0; i < rest.length; i++) {
    final a = rest[i];
    if (a == '--ci') {
      opts['ci'] = 'true';
    } else if (a == '--platform' || a == '--tag') {
      if (i + 1 < rest.length) {
        opts[a] = rest[++i];
        opts[a.substring(2)] = rest[i];
      }
    }
  }

  switch (sub) {
    case 'apply-patches':
      await applyPatches(opts);
    case 'gen-build-info':
      await genBuildInfo(opts);
    case 'restore-patches':
      await restorePatches();
    default:
      _r.error('unknown subcommand: $sub');
  }
}
