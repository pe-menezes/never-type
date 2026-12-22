#!/usr/bin/env python3
"""The install scripts when a run does not go the plain way.

Same ground rules as test-install-scripts.py, whose ScriptCase this file loads:
each test runs copies of the scripts in a temporary folder with a temporary
HOME, the pinned address, sha256 and /Applications swapped in the copy, the
system PATH plus stubs, and a server on 127.0.0.1. Nothing here downloads from
the internet.

What these cover: a run cut short (Ctrl-C, a closed terminal, a kill), in a
download or between the two renames that swap the app, two runs at once, a
model folder and a cmake cache the person cannot write in, the first install on
a machine, a build that gets past whisper.cpp, paths with spaces, accents, `&`,
quotes, `$` and a backtick, and an update driven by scripts/update.sh, which
calls build-app.sh, install.sh and verify-install.sh after its pull.
"""
import hashlib
import importlib.util
import io
import os
from pathlib import Path
import shutil
import signal
import subprocess
import tarfile
import threading
import time
import unittest

SCRIPTS = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location('install_scripts', SCRIPTS / 'test-install-scripts.py')
base = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(base)

# A shell without job control starts a background command with SIGINT ignored,
# exec keeps it ignored, and a bash script cannot trap a signal ignored when it
# started: the Ctrl-C cases would then never reach the scripts. Python's own
# handler goes back in, and exec resets a handled signal to the default.
if signal.getsignal(signal.SIGINT) == signal.SIG_IGN:
    signal.signal(signal.SIGINT, signal.default_int_handler)

BASH = base.BASH
MODEL_NAME = base.MODEL_NAME
FIXTURE = base.FIXTURE
CMAKE_ARCHIVE = base.CMAKE_ARCHIVE
CMAKE_ARCHIVE_SHA256 = base.CMAKE_ARCHIVE_SHA256
WAIT_CEILING = 30
# What a frozen cmake download sends before it stops. Large enough that curl's
# write buffer reaches the file (the 200-byte fixture package stays in it), and
# it never completes, so its checksum does not matter.
STALLED_PACKAGE = b'\x1f\x8b' + b'\0' * 131072


def archive_with_program(body):
    buffer = io.BytesIO()
    with tarfile.open(fileobj=buffer, mode='w:gz') as archive:
        info = tarfile.TarInfo('cmake-4.5.2-macos-universal/CMake.app/Contents/bin/cmake')
        info.size = len(body)
        info.mode = 0o755
        archive.addfile(info, io.BytesIO(body))
    return buffer.getvalue()


class AuditHandler(base.Handler):
    def do_GET(self):
        spec = self.server.routes.get(self.path)
        if spec is not None and spec[0] == 'stall':
            # Sends half the body and then nothing, like a link that froze: the
            # client is mid-download for as long as the probe needs.
            self.server.hits.append(self.path)
            body = spec[1]
            self.send_response(200)
            self.send_header('Content-Type', 'application/octet-stream')
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body[:len(body) // 2])
            self.wfile.flush()
            self.server.release.wait(120)
            self.close_connection = True
            return
        if spec is not None and spec[0] == 'together':
            # Answers only once two clients are asking, so two runs are
            # downloading at the same time by construction, not by timing.
            self.server.hits.append(self.path)
            try:
                self.server.barrier.wait(WAIT_CEILING)
            except threading.BrokenBarrierError:
                pass
            body = spec[1]
            self.send_response(200)
            self.send_header('Content-Type', 'application/octet-stream')
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        super().do_GET()


class AuditServer(base.Server):
    def __init__(self):
        self.httpd = base.http.server.ThreadingHTTPServer(('127.0.0.1', 0), AuditHandler)
        self.httpd.daemon_threads = True
        self.httpd.handle_error = lambda request, address: None
        self.httpd.routes = {}
        self.httpd.hits = []
        self.httpd.release = threading.Event()
        self.httpd.barrier = threading.Barrier(2)
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)
        self.thread.start()

    def close(self):
        self.httpd.release.set()
        self.httpd.barrier.abort()
        super().close()


class AuditCase(base.ScriptCase):
    def setUp(self):
        super().setUp()
        self.server = AuditServer()
        self.addCleanup(self.server.close)

    def spawn(self, name):
        """Starts a script in a session of its own, as a terminal would run it."""
        self.check_stubs()
        return subprocess.Popen([BASH, str(self.repo / 'scripts' / name)], env=self.env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                                start_new_session=True)

    def finish(self, proc):
        try:
            out, _ = proc.communicate(timeout=WAIT_CEILING)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            out, _ = proc.communicate()
            self.fail('the script did not end after the signal:\n' + out)
        self.assert_stayed_inside()
        return proc.returncode, base.re.sub(r'\x1b\[[0-9;]*m', '', out)

    def wait_for_partial(self, folder, prefix, proc):
        """Until a temporary with bytes in it exists: the download is underway."""
        deadline = time.monotonic() + WAIT_CEILING
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                self.fail('the script ended before the download started:\n' + proc.stdout.read())
            if folder.exists():
                for entry in folder.iterdir():
                    if entry.name.startswith(prefix) and entry.stat().st_size > 0:
                        return entry
            time.sleep(0.05)
        os.killpg(proc.pid, signal.SIGKILL)
        self.fail('no temporary with bytes in %s' % folder)

    def security_calls(self):
        # Only the verb: the arguments of unlock-keychain carry the password.
        return [' '.join(line.split(' ')[:2]) for line in self.stub_calls('security')]


INTERRUPTIONS = {
    # How the person stops it: Ctrl-C and closing the terminal reach the whole
    # foreground group. The `kill` case is a SIGTERM sent to the whole group as
    # well, and not a `kill <pid>` of the script alone.
    'ctrl-c': signal.SIGINT,
    'terminal closed': signal.SIGHUP,
    'kill': signal.SIGTERM,
}


class FetchModelAuditTests(AuditCase):
    """scripts/fetch-model.sh when the run does not end on its own."""

    def test_an_interrupted_download_leaves_the_old_model_and_no_temporary(self):
        self.server.routes['/model'] = ('stall', FIXTURE)
        self.copy_fetch_model(self.server.base + '/model')
        self.dest.parent.mkdir(parents=True)
        for name, sig in INTERRUPTIONS.items():
            with self.subTest(interruption=name):
                for entry in self.model_dir.iterdir():
                    entry.unlink()
                self.dest.write_bytes(b'previous installation')
                proc = self.spawn('fetch-model.sh')
                self.wait_for_partial(self.model_dir, '.model.', proc)
                os.killpg(proc.pid, sig)
                code, out = self.finish(proc)
                self.assertNotEqual(code, 0, out)
                self.assertEqual(self.dest.read_bytes(), b'previous installation', out)
                self.assertEqual(self.leftovers(self.model_dir), [MODEL_NAME],
                                 'a temporary of the interrupted download stayed:\n' + out)

    def test_two_runs_at_once_both_end_with_the_model(self):
        self.server.routes['/model'] = ('together', FIXTURE)
        self.copy_fetch_model(self.server.base + '/model')
        first = self.spawn('fetch-model.sh')
        second = self.spawn('fetch-model.sh')
        results = [self.finish(first), self.finish(second)]
        for code, out in results:
            self.assertEqual(code, 0, out)
        self.assertEqual(self.server.hits, ['/model', '/model'])
        self.assertEqual(self.dest.read_bytes(), FIXTURE)
        self.assertEqual(self.leftovers(self.model_dir), [MODEL_NAME])

    def test_a_model_folder_without_write_permission_fails_and_keeps_the_model(self):
        self.server.routes['/model'] = ('body', 200, FIXTURE, 'application/octet-stream')
        self.copy_fetch_model(self.server.base + '/model')
        self.dest.parent.mkdir(parents=True)
        self.dest.write_bytes(b'previous installation')
        self.model_dir.chmod(0o555)
        self.addCleanup(self.model_dir.chmod, 0o755)
        code, out = self.run_script('fetch-model.sh')
        self.assertNotEqual(code, 0, out)
        self.assertEqual(self.dest.read_bytes(), b'previous installation')
        self.assertEqual(self.leftovers(self.model_dir), [MODEL_NAME])
        self.assertEqual(self.server.hits, [])
        tail = base.last_error(out)
        self.assertIn('cannot write in %s' % self.model_dir, tail)
        self.assertIn('Nothing was changed', tail)
        self.assertNotIn('mkstemp', out)


class PinnedCmakeAuditTests(AuditCase):
    """scripts/pinned-cmake.sh, the acceptance of the package."""

    def setUp(self):
        super().setUp()
        self.cache = self.repo / '.cache'
        self.cache.mkdir()
        self.work = self.root / 'work'
        self.work.mkdir()
        self.archive_path = self.cache / 'cmake-4.5.2-macos-universal.tar.gz'

    def copy_library(self, url):
        target = self.copy('pinned-cmake.sh')
        self.assertEqual(base.swap(target, base.PINNED_CMAKE_URL, url), 1)
        self.assertEqual(base.swap(target, base.PINNED_CMAKE_SHA256, CMAKE_ARCHIVE_SHA256), 1)

    def resolve(self):
        self.check_stubs()
        code = ('source "$1"; if locate_cmake "$2" "$3"; then echo "path=$CMAKE_BIN"; '
                '"$CMAKE_BIN" --version; else echo "reason=$CMAKE_ERROR"; exit 1; fi')
        result = subprocess.run([BASH, '-euo', 'pipefail', '-c', code, 'test',
                                 str(self.repo / 'scripts/pinned-cmake.sh'), str(self.cache), str(self.work)],
                                env=self.env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        return result.returncode, result.stdout

    def test_a_cached_package_that_does_not_check_out_never_runs_even_when_it_cannot_be_deleted(self):
        # A real tar.gz with the right layout and other bytes: what a package
        # from another source, or a tampered one, looks like in .cache/.
        self.archive_path.write_bytes(archive_with_program(b'#!/bin/sh\necho "unverified cmake $*"\n'))
        self.server.routes['/cmake.tar.gz'] = ('body', 200, CMAKE_ARCHIVE, 'application/gzip')
        self.copy_library(self.server.base + '/cmake.tar.gz')
        # A .cache/ the person cannot write in, as one left by a run under sudo.
        self.cache.chmod(0o555)
        self.addCleanup(self.cache.chmod, 0o755)
        code, out = self.resolve()
        self.assertNotIn('unverified cmake', out)
        self.assertNotIn('fake cmake', out)
        self.assertNotEqual(code, 0, out)
        # Nothing is downloaded, so nothing may say it is, and the way out is
        # the folder's permission; running again is the caller's line to add.
        self.assertNotIn('downloading it again', out)
        reason = out[out.index('reason='):]
        self.assertIn('Nothing was run from it', reason)
        self.assertIn('Make %s writable for you' % self.cache, reason)
        self.assertIn('delete %s' % self.archive_path, reason)
        self.assertNotIn('again', reason)
        self.assertEqual(self.server.hits, [], 'downloaded with nowhere to keep it')
        self.assertEqual(self.leftovers(self.work), [], 'the package that does not check out was extracted')

    def test_a_cache_without_write_permission_fails_before_the_download(self):
        # 89 MB downloaded only to fail on the move is the cost this avoids.
        self.server.routes['/cmake.tar.gz'] = ('body', 200, CMAKE_ARCHIVE, 'application/gzip')
        self.copy_library(self.server.base + '/cmake.tar.gz')
        self.cache.chmod(0o555)
        self.addCleanup(self.cache.chmod, 0o755)
        code, out = self.resolve()
        self.assertNotEqual(code, 0, out)
        self.assertNotIn('fake cmake', out)
        reason = out[out.index('reason='):]
        self.assertIn(str(self.cache), reason)
        self.assertEqual(self.server.hits, [], 'downloaded into a cache it cannot keep')
        self.assertEqual(self.leftovers(self.work), [])


class BuildAppAuditCase(AuditCase):
    """build-app.sh with a keychain stub that behaves like the real one."""

    def setUp(self):
        super().setUp()
        self.copy('build-app.sh')
        base.write_executable(self.stubs / 'swift', 'echo "Apple Swift version 6.1.2 (swift-6.1.2-RELEASE)"')
        # A keychain that behaves: no identity until one is imported, and the
        # file appears when it is created, as the real command does.
        base.write_executable(self.stubs / 'security', '''
printf "%s\\n" "$(basename "$0") $*" >> "$STUB_LOG"
case "$1" in
  find-identity) [ -f "$STUB_STATE/identity" ] && echo '  1) 0000 "NeverType Local Signing"' ;;
  create-keychain) for last in "$@"; do :; done; touch "$last" ;;
  import) touch "$STUB_STATE/identity" ;;
  list-keychains) echo "    \\"$HOME/Library/Keychains/login.keychain-db\\"" ;;
esac
exit 0''')
        self.keychain = self.home / 'Library/Keychains/nevertype-signing.keychain-db'
        self.keychain.parent.mkdir(parents=True)
        # Not a git checkout: the commit check refuses it before any clone.
        (self.repo / '.cache/whisper-src').mkdir(parents=True)
        self.cache = self.repo / '.cache'

    def library(self, url):
        target = self.copy('pinned-cmake.sh')
        base.swap(target, base.PINNED_CMAKE_URL, url)
        base.swap(target, base.PINNED_CMAKE_SHA256, CMAKE_ARCHIVE_SHA256)

    def existing_identity(self):
        self.keychain.write_text('')
        self.keychain.chmod(0o600)
        (self.state / 'identity').write_text('')

    def assert_locked_and_clean(self, out):
        calls = self.security_calls()
        self.assertTrue(calls, out)
        self.assertEqual(calls[-1], 'security lock-keychain', '%s\n%s' % (calls, out))
        self.assertEqual(self.leftovers(self.tmpdir), [], 'something stayed in TMPDIR:\n' + out)

    def wait_for_cmake_download(self, proc):
        """Until the cmake download has bytes on disk, wherever it writes them."""
        deadline = time.monotonic() + WAIT_CEILING
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                self.fail('the script ended before the download started:\n' + proc.stdout.read())
            for folder in (self.cache, self.tmpdir):
                for entry in folder.rglob('*'):
                    if entry.is_file() and entry.stat().st_size > 0 and 'whisper-src' not in entry.parts:
                        return entry
            time.sleep(0.05)
        os.killpg(proc.pid, signal.SIGKILL)
        self.fail('no cmake download with bytes in %s or %s' % (self.cache, self.tmpdir))


class BuildAppAuditTests(BuildAppAuditCase):
    """build-app.sh cut short in the cmake download, and on the first install."""

    def test_an_interrupted_cmake_download_locks_the_keychain_and_removes_the_extraction_folder(self):
        self.existing_identity()
        self.server.routes['/cmake.tar.gz'] = ('stall', STALLED_PACKAGE)
        self.library(self.server.base + '/cmake.tar.gz')
        for name, sig in INTERRUPTIONS.items():
            with self.subTest(interruption=name):
                self.log.write_text('')
                proc = self.spawn('build-app.sh')
                self.wait_for_cmake_download(proc)
                os.killpg(proc.pid, sig)
                code, out = self.finish(proc)
                self.assertNotEqual(code, 0, out)
                self.assert_locked_and_clean(out)
                # Up to 89 MB per interrupted run, under a new name each time
                # if it sat in the cache: only the checked package goes there.
                self.assertEqual(self.leftovers(self.cache), ['whisper-src'],
                                 'a partial download stayed in the cache:\n' + out)

    def test_first_install_on_the_machine_with_a_failed_cmake_download_locks_and_leaves_no_key(self):
        self.server.routes['/cmake.tar.gz'] = ('body', 403, b'Forbidden\n', 'text/plain')
        self.library(self.server.base + '/cmake.tar.gz')
        code, out = self.run_script('build-app.sh')
        self.assertNotEqual(code, 0, out)
        calls = self.security_calls()
        self.assertIn('security create-keychain', calls, out)
        self.assertIn('security import', calls, out)
        self.assertIn('403', base.last_error(out))
        # The certificate's temporary folder held a passwordless RSA key, and it
        # was made where this test looks.
        imports = [line for line in self.stub_calls('security') if line.startswith('security import ')]
        self.assertTrue(imports and imports[0].startswith('security import %s/' % self.tmpdir), imports)
        self.assert_locked_and_clean(out)


# A cmake that does what build-app.sh needs from it: configure creates the
# build folder, and the build leaves the six archives the script copies.
WORKING_CMAKE = archive_with_program(b'''#!/bin/sh
echo "fake cmake $*"
case "$1" in
  -S) mkdir -p "$4" ;;
  --build) for lib in libwhisper.a libggml.a libggml-base.a libggml-cpu.a libggml-metal.a libggml-blas.a; do
             echo "$lib" > "$2/$lib"; done ;;
esac
''')


class BuildAppToTheEndAuditTests(BuildAppAuditCase):
    """build-app.sh past the whisper.cpp commit check, which a stubbed git answers.

    The other build-app.sh tests end inside build_whisper_static, where a
    CMAKE_WORK local to the function is still visible to the EXIT trap. These
    end after it returned: at the last line, and on a plain command that fails
    under `set -e`.
    """

    def setUp(self):
        super().setUp()
        src = self.repo / '.cache/whisper-src'
        (src / 'include').mkdir(parents=True)
        (src / 'include/whisper.h').write_text('')
        (src / 'ggml/include').mkdir(parents=True)
        (src / 'ggml/include/ggml.h').write_text('')
        (src / 'models').mkdir()
        (src / 'models/for-tests-silero-v6.2.0-ggml.bin').write_bytes(b'lmgg' + b'\0' * 900 * 1024)
        (self.repo / 'assets').mkdir()
        (self.repo / 'assets/NeverTypeIcon.svg').write_text('<svg/>')
        base.write_executable(self.stubs / 'git', '''
case "$*" in
  *"rev-parse --short HEAD"*) echo abc1234 ;;
  *"rev-parse HEAD"*) echo 306c88f4d1286aec1bf96e544632897886af5501 ;;
  *"diff --quiet HEAD"*) exit 0 ;;
  *) echo "unexpected git $*" >&2; exit 1 ;;
esac''')
        bin_dir = self.state / 'release'
        bin_dir.mkdir()
        base.write_executable(bin_dir / 'NeverType', 'exit 0')
        base.write_executable(self.stubs / 'swift', '''
case "$*" in
  --version) echo "Apple Swift version 6.1.2 (swift-6.1.2-RELEASE)" ;;
  *--show-bin-path*) echo "$STUB_STATE/release" ;;
  build*) [ -f "$STUB_STATE/swift-fails" ] && { echo "error: compile failed" >&2; exit 1; }; exit 0 ;;
esac''')
        base.write_executable(self.stubs / 'sips', '''
while [ $# -gt 0 ]; do [ "$1" = --out ] && { echo png > "$2"; exit 0; }; shift; done; exit 1''')
        base.write_executable(self.stubs / 'iconutil', '''
while [ $# -gt 0 ]; do [ "$1" = -o ] && { echo icns > "$2"; exit 0; }; shift; done; exit 1''')
        base.write_executable(self.stubs / 'codesign', '''
printf "%s\\n" "codesign $*" >> "$STUB_LOG"
case " $* " in
  *" -dvvv "*) echo "Authority=NeverType Local Signing" >&2 ;;
  *" -d "*) echo "designated => certificate leaf = H\\"0\\"" >&2 ;;
esac
exit 0''')
        self.check_more = ('git', 'swift', 'sips', 'iconutil')
        self.existing_identity()
        self.server.routes['/cmake.tar.gz'] = ('body', 200, WORKING_CMAKE, 'application/gzip')
        target = self.copy('pinned-cmake.sh')
        base.swap(target, base.PINNED_CMAKE_URL, self.server.base + '/cmake.tar.gz')
        base.swap(target, base.PINNED_CMAKE_SHA256, hashlib.sha256(WORKING_CMAKE).hexdigest())

    def check_stubs(self):
        super().check_stubs()
        resolved = subprocess.run(
            [BASH, '-c', 'for c in "$@"; do command -v "$c"; done', 'probe', *self.check_more],
            env=self.env, capture_output=True, text=True).stdout.split()
        self.assertEqual(resolved, [str(self.stubs / c) for c in self.check_more])

    def test_a_build_that_succeeds_locks_the_keychain_and_removes_the_extraction_folder(self):
        code, out = self.run_script('build-app.sh')
        self.assertEqual(code, 0, out)
        self.assertIn('cmake at %s/' % self.tmpdir, out)
        self.assertIn('fake cmake', (self.repo / '.cache/whisper-build.log').read_text())
        self.assertTrue((self.repo / 'build/NeverType.app/Contents/Info.plist').exists(), out)
        self.assertEqual(self.leftovers(self.cache),
                         ['cmake-4.5.2-macos-universal.tar.gz', 'whisper-build.log', 'whisper-src',
                          'whisper-static'])
        self.assert_locked_and_clean(out)

    def test_a_command_that_fails_under_set_e_after_whisper_still_locks_and_cleans(self):
        (self.state / 'swift-fails').write_text('')
        code, out = self.run_script('build-app.sh')
        self.assertNotEqual(code, 0, out)
        self.assertIn('compile failed', out)
        self.assertIn('cmake at %s/' % self.tmpdir, out)
        self.assertTrue((self.repo / 'vendor/whisper/MANIFEST').exists(), out)
        self.assert_locked_and_clean(out)


class SpecialPathTests(AuditCase):
    """A clone and a HOME with spaces, accents, `&` and quotes in their names."""

    def setUp(self):
        super().setUp()
        self.repo = self.root / 'Meu Repositório & "duplas" \'simples\''
        (self.repo / 'scripts').mkdir(parents=True)
        self.home = self.root / 'Usuário Ação & "x" \'y\''
        self.home.mkdir()
        self.env['HOME'] = str(self.home)
        self.model_dir = self.home / 'Library/Application Support/NeverType/models'
        self.dest = self.model_dir / MODEL_NAME
        self.copy_with_applications('install.sh')
        base.write_executable(self.repo / 'scripts/build-app.sh', '''
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mkdir -p "$root/build/NeverType.app/Contents"
echo new > "$root/build/NeverType.app/Contents/marker"''')
        installed = self.apps / 'NeverType.app/Contents'
        installed.mkdir(parents=True)
        (installed / 'marker').write_text('old\n')

    def installed_marker(self):
        return (self.apps / 'NeverType.app/Contents/marker').read_text()

    def test_install_downloads_the_model_and_swaps_the_app(self):
        self.server.routes['/model'] = ('body', 200, FIXTURE, 'application/octet-stream')
        self.copy_fetch_model(self.server.base + '/model')
        code, out = self.run_script('install.sh')
        self.assertEqual(code, 0, out)
        self.assertEqual(self.dest.read_bytes(), FIXTURE)
        self.assertEqual(self.leftovers(self.model_dir), [MODEL_NAME])
        self.assertEqual(self.installed_marker(), 'new\n')
        self.assertEqual(self.stub_calls('open'), ['open %s/NeverType.app' % self.apps])

    def test_install_takes_the_model_brought_into_models(self):
        self.copy_fetch_model(base.refused_url())
        source = self.repo / 'models' / MODEL_NAME
        source.parent.mkdir()
        source.write_bytes(FIXTURE)
        code, out = self.run_script('install.sh')
        self.assertEqual(code, 0, out)
        self.assertEqual(self.dest.read_bytes(), FIXTURE)
        self.assertEqual(self.installed_marker(), 'new\n')


class HomeWithShellCharactersTests(AuditCase):
    """A HOME with a space, an accent, `&`, both quotes, `$USER` and a
    backtick, on a Mac whose /Applications is not writable: install.sh puts the
    app in that HOME's ~/Applications, opens it and names it in the
    permissions text exactly as it is written, with nothing in the name run or
    expanded, and verify-install.sh checks the same path. The guard in front of
    rm, cp, mkdir and mv fails the test if any of them is given a path the
    shell split or expanded out of the test's folder."""

    def setUp(self):
        super().setUp()
        self.home = self.root / 'home dir' / 'Jo$USER ão `id` & "dq" \'sq\''
        self.home.mkdir(parents=True)
        self.env['HOME'] = str(self.home)
        self.user_apps = self.home / 'Applications'
        self.model_dir = self.home / 'Library/Application Support/NeverType/models'
        self.dest = self.model_dir / MODEL_NAME
        # The app comes up when it is opened, so verify-install.sh sees it.
        base.write_executable(self.stubs / 'open',
                              'printf "%s\\n" "open $*" >> "$STUB_LOG"\n: > "$STUB_STATE/running"')
        self.copy_with_applications('install.sh')
        self.copy_with_applications('verify-install.sh')
        base.write_executable(self.repo / 'scripts/build-app.sh', '''
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mkdir -p "$root/build/NeverType.app/Contents/Resources"
echo new > "$root/build/NeverType.app/Contents/marker"
{ printf 'lmgg'; head -c 921600 /dev/zero; } > "$root/build/NeverType.app/Contents/Resources/ggml-silero-v6.2.0.bin"''')
        self.copy_fetch_model(base.refused_url())
        base.sparse_model(self.dest)
        self.read_only(self.apps)
        (self.state / 'running').write_text('')

    def test_install_and_verify_use_a_home_with_shell_characters_as_it_is(self):
        app = '%s/NeverType.app' % self.user_apps
        code, out = self.run_script('install.sh')
        self.assertEqual(code, 0, out)
        self.assertEqual(self.marker(self.user_apps), 'new')
        self.assertEqual(self.leftovers(self.user_apps), ['NeverType.app'])
        self.assertEqual(self.leftovers(self.apps), [])
        self.assertEqual(self.stub_calls('open'), ['open %s' % app])
        self.assertIn('click + and choose %s.' % app, out)
        self.assertNotIn('uid=', out, 'a backtick in HOME ran')
        said = [line for line in out.splitlines() if 'needs no administrator' in line]
        self.assertEqual(len(said), 1, out)
        self.assertIn(str(self.user_apps), said[0])

        code, out = self.run_script('verify-install.sh')
        self.assertEqual(code, 0, out)
        self.assertIn('installed at %s' % app, out)
        self.assertEqual(self.stub_calls('codesign')[-1], 'codesign --verify --strict %s' % app)


class InstallCutBetweenTheRenamesTests(AuditCase):
    """scripts/install.sh cut short after the installed app moved aside and
    before the new one went in: the previous app goes back to its place, and
    nothing hidden stays beside it."""

    def setUp(self):
        super().setUp()
        self.copy_with_applications('install.sh')
        self.stub_build_app()
        self.copy_fetch_model(base.refused_url())
        base.sparse_model(self.dest)

    def cut_between_the_renames(self, folder):
        app = folder / 'NeverType.app'
        for name, sig in INTERRUPTIONS.items():
            with self.subTest(interruption=name):
                if app.exists():
                    shutil.rmtree(app)
                self.bundle(folder)
                before = base.snapshot(app)
                self.log.write_text('')
                (self.state / 'running').write_text('')
                # The rename of the new app into place sends the signal to the
                # whole run, as Ctrl-C, a closed terminal or a kill would.
                self.make_fail('mv', base.STAGED_APP, sig.name[len('SIG'):])
                proc = self.spawn('install.sh')
                code, out = self.finish(proc)
                self.assertNotEqual(code, 0, out)
                self.assertIn('made to fail: mv', self.log.read_text(), 'the run never reached the rename')
                self.assertTrue(self.stub_calls('pkill'), out)
                self.assertEqual(base.snapshot(app), before, 'the previous app is not whole in its place:\n' + out)
                self.assertEqual(self.leftovers(folder), ['NeverType.app'], 'a hidden folder stayed:\n' + out)
                self.assertEqual(self.stub_calls('open'), [])

    def test_a_cut_between_the_renames_puts_the_previous_app_back_in_applications(self):
        self.cut_between_the_renames(self.apps)

    def test_a_cut_between_the_renames_puts_the_previous_app_back_in_home_applications(self):
        self.read_only(self.apps)
        self.cut_between_the_renames(self.user_apps)


class InstalledAppIsTheBuildTests(AuditCase):
    """After a swap that goes the plain way, the app in place is the build,
    path for path and byte for byte, with nothing of the previous app inside
    it: the cleanup that runs after every swap puts the previous app back only
    when nothing is in place. Twice in a row, as two updates would."""

    def setUp(self):
        super().setUp()
        self.copy_with_applications('install.sh')
        self.stub_build_app()
        self.copy_fetch_model(base.refused_url())
        base.sparse_model(self.dest)

    def swap_twice(self, folder):
        self.bundle(folder)
        built = self.repo / 'build/NeverType.app'
        for run in ('first', 'second'):
            with self.subTest(run=run):
                (self.state / 'running').write_text('')
                code, out = self.run_script('install.sh')
                self.assertEqual(code, 0, out)
                self.assertEqual(base.snapshot(folder / 'NeverType.app'), base.snapshot(built),
                                 'the installed app is not the build:\n' + out)
                self.assertEqual(self.leftovers(folder), ['NeverType.app'], out)

    def test_the_app_in_applications_is_the_build_after_each_swap(self):
        self.swap_twice(self.apps)

    def test_the_app_in_home_applications_is_the_build_after_each_swap(self):
        self.read_only(self.apps)
        self.swap_twice(self.user_apps)


class OwnerIsTheAppsTests(AuditCase):
    """The stop for an app this user cannot replace names the owner of the app,
    not of its folder: /Applications belongs to root on every Mac, and the way
    out is the account that installed the app. stat answers a different owner
    for the app and for everything else, so taking it from the folder shows."""

    def setUp(self):
        super().setUp()
        self.copy_with_applications('install.sh')
        self.stub_build_app()
        self.copy_fetch_model(base.refused_url())
        base.sparse_model(self.dest)
        (self.state / 'running').write_text('')
        self.app = self.bundle(self.apps)
        base.write_executable(self.stubs / 'stat', '''
if [ "$#" -eq 2 ] && [ "$1" = "-f%%Su" ]; then
  if [ "$2" = "%s" ]; then echo someone-else; else echo root; fi
  exit 0
fi
exec /usr/bin/stat "$@"''' % self.app)

    def assert_owner_named(self, code, out):
        self.assertNotEqual(code, 0, out)
        self.assertEqual(self.stub_calls('build-app.sh'), [], 'it compiled before stopping')
        self.assertEqual(self.marker(self.apps), 'old')
        error = base.last_error(out)
        self.assertIn('- Update it from the account it belongs to, someone-else.', error)
        self.assertNotIn('belongs to root', error)
        return error

    def test_an_app_that_refuses_writing_names_its_own_owner(self):
        self.read_only(self.app)
        code, out = self.run_script('install.sh')
        error = self.assert_owner_named(code, out)
        self.assertIn('this user cannot write in it, and it belongs to someone-else.', error)

    def test_a_folder_that_refuses_writing_still_names_the_owner_of_the_app(self):
        self.read_only(self.apps)
        code, out = self.run_script('install.sh')
        error = self.assert_owner_named(code, out)
        self.assertIn('this user cannot write in %s.' % self.apps, error)


class UpdateAuditTests(AuditCase):
    """scripts/update.sh, running install.sh and verify-install.sh after its pull."""

    def setUp(self):
        super().setUp()
        self.env.update({
            'GIT_CONFIG_NOSYSTEM': '1',
            'GIT_AUTHOR_NAME': 'test', 'GIT_AUTHOR_EMAIL': 'test@example.invalid',
            'GIT_COMMITTER_NAME': 'test', 'GIT_COMMITTER_EMAIL': 'test@example.invalid',
        })
        # The app comes back up when it is opened, so verify-install.sh sees it.
        base.write_executable(self.stubs / 'open',
                              'printf "%s\\n" "open $*" >> "$STUB_LOG"\ntouch "$STUB_STATE/running"')
        remote = self.root / 'remote.git'
        seed = self.root / 'seed'
        self.git('init', '-q', '--bare', '--initial-branch=main', str(remote))
        self.git('clone', '-q', str(remote), str(seed))
        scripts = seed / 'scripts'
        scripts.mkdir()
        shutil.rmtree(self.repo)
        self.repo = seed
        for name in ('update.sh', 'install.sh', 'verify-install.sh'):
            self.copy_with_applications(name)
        self.write_build('v1')
        self.git('-C', str(seed), 'add', '-A')
        self.git('-C', str(seed), 'commit', '-q', '-m', 'v1')
        self.git('-C', str(seed), 'push', '-q', 'origin', 'HEAD:main')
        self.clone = self.root / 'clone'
        self.git('clone', '-q', '--branch', 'main', str(remote), str(self.clone))
        # The new version on the remote; the clone is one commit behind.
        self.write_build('v2')
        self.git('-C', str(seed), 'commit', '-q', '-am', 'v2')
        self.git('-C', str(seed), 'push', '-q', 'origin', 'HEAD:main')
        installed = self.apps / 'NeverType.app/Contents'
        installed.mkdir(parents=True)
        (installed / 'marker').write_text('old\n')
        (self.state / 'running').write_text('')

    def git(self, *args):
        result = subprocess.run(['/usr/bin/git', *args], env=self.env, capture_output=True, text=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result.stdout

    def write_build(self, version):
        # The real build-app.sh touches the signing keychain; this one leaves a
        # bundle with the voice activity model verify-install.sh looks for.
        base.write_executable(self.repo / 'scripts/build-app.sh', '''
printf "%%s\\n" "build-app.sh" >> "$STUB_LOG"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
mkdir -p "$root/build/NeverType.app/Contents/Resources"
echo %s > "$root/build/NeverType.app/Contents/marker"
vad="$root/build/NeverType.app/Contents/Resources/ggml-silero-v6.2.0.bin"
printf lmgg > "$vad"
head -c 921600 /dev/zero >> "$vad"''' % version)

    def commit_fetch_model(self, url):
        """fetch-model.sh as the remote's version carries it, with the pins swapped."""
        seed = self.repo
        self.copy_fetch_model(url)
        self.git('-C', str(seed), 'add', '-A')
        self.git('-C', str(seed), 'commit', '-q', '-m', 'fetch-model')
        self.git('-C', str(seed), 'push', '-q', 'origin', 'HEAD:main')
        self.repo = self.clone

    def installed_marker(self):
        return (self.apps / 'NeverType.app/Contents/marker').read_text()

    def test_an_update_keeps_a_model_the_app_accepts_with_no_network_for_it(self):
        self.commit_fetch_model(base.refused_url())
        base.sparse_model(self.dest)
        Path(str(self.dest) + '.sha256').write_text('0' * 64 + '\n')
        code, out = self.run_script('update.sh')
        self.assertEqual(code, 0, out)
        self.assertEqual(self.installed_marker(), 'v2\n')
        self.assertEqual(self.dest.stat().st_size, base.ACCEPTED_BYTES)
        self.assertEqual(self.server.hits, [])
        self.assertIn('Pulling', out)

    def test_an_update_whose_model_does_not_come_keeps_the_running_app(self):
        self.server.routes['/model'] = ('body', 403, b'Forbidden\n', 'text/plain')
        self.commit_fetch_model(self.server.base + '/model')
        code, out = self.run_script('update.sh')
        self.assertNotEqual(code, 0, out)
        self.assertEqual(self.installed_marker(), 'old\n')
        self.assertEqual(self.stub_calls('pkill'), [])
        self.assertTrue((self.state / 'running').exists())
        self.assertIn('nothing was replaced', out)
        self.assertIn('returned error: 403', out)


if __name__ == '__main__':
    unittest.main()
