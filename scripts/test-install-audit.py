#!/usr/bin/env python3
"""Audit probes for the one-command install, on top of test-install-scripts.py.

Same ground rules as that file, whose ScriptCase this one loads: each probe runs
copies of the scripts in a temporary folder with a temporary HOME, the pinned
address, sha256 and /Applications swapped in the copy, the system PATH plus
stubs, and a server on 127.0.0.1. Before anything runs, the commands that would
reach the installed app, the signing keychain or the machine identity resolve to
stubs. Nothing here downloads from the internet.

What these add: an interrupted run (Ctrl-C, a closed terminal, a kill), two runs
at once, a cached cmake package that cannot be deleted, the first install on a
machine, paths with spaces, accents, `&` and quotes, and an update driven by
scripts/update.sh, which this change did not touch and which calls three of the
scripts it changed.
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

BASH = base.BASH
MODEL_NAME = base.MODEL_NAME
FIXTURE = base.FIXTURE
CMAKE_ARCHIVE = base.CMAKE_ARCHIVE
CMAKE_ARCHIVE_SHA256 = base.CMAKE_ARCHIVE_SHA256
# Beyond the executor's five: the update reads the plist with `defaults`, and
# build-app.sh derives the keychain password from `ioreg`. Stubbed, so no probe
# reads this machine's identity or prints anything derived from it.
#
# And `mktemp`, which only gets a folder: on macOS `mktemp -d` with no template
# ignores TMPDIR and uses the per-user temporary folder (measured 2026-12-22:
# `env TMPDIR=<folder>/ mktemp -d` answered /var/folders/.../T/tmp.XXXX). Then
# the extracted cmake and the certificate folder land outside the test's
# folder, where an assertion on TMPDIR cannot see them. The stub passes every
# call through, and gives `mktemp -d` a template inside TMPDIR.
STUBBED = base.STUBBED + ('defaults', 'ioreg', 'mktemp')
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
        base.write_executable(self.stubs / 'defaults', 'exit 1')
        base.write_executable(self.stubs / 'ioreg',
                              'echo \'    "IOPlatformUUID" = "00000000-0000-4000-8000-000000000000"\'')
        base.write_executable(self.stubs / 'mktemp', '''
if [ "$#" -eq 1 ] && [ "$1" = -d ]; then
  exec /usr/bin/mktemp -d "${TMPDIR%/}/tmp.XXXXXXXXXX"
fi
exec /usr/bin/mktemp "$@"''')

    def check_stubs(self):
        resolved = subprocess.run(
            [BASH, '-c', 'for c in "$@"; do command -v "$c"; done', 'probe', *STUBBED],
            env=self.env, capture_output=True, text=True).stdout.split()
        self.assertEqual(resolved, [str(self.stubs / c) for c in STUBBED],
                         'a command would reach the real system')

    def run_script(self, name, *args):
        self.check_stubs()
        return super().run_script(name, *args)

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
    # foreground group; a kill from another window reaches the group too.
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
        self.assertNotEqual(code, 0, out)
        self.assertIn('reason=', out)


class BuildAppAuditTests(AuditCase):
    """scripts/build-app.sh: the EXIT trap on the paths the executor's tests leave out."""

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

    def test_an_interrupted_cmake_download_locks_the_keychain_and_removes_the_extraction_folder(self):
        self.existing_identity()
        self.server.routes['/cmake.tar.gz'] = ('stall', STALLED_PACKAGE)
        self.library(self.server.base + '/cmake.tar.gz')
        for name, sig in INTERRUPTIONS.items():
            with self.subTest(interruption=name):
                # The partial is a finding of its own (below); each case
                # starts without one, and without what an earlier case left.
                for entry in self.cache.iterdir():
                    if entry.name.startswith('.cmake.'):
                        entry.unlink()
                for entry in self.tmpdir.iterdir():
                    shutil.rmtree(entry)
                self.log.write_text('')
                proc = self.spawn('build-app.sh')
                self.wait_for_partial(self.cache, '.cmake.', proc)
                os.killpg(proc.pid, sig)
                code, out = self.finish(proc)
                self.assertNotEqual(code, 0, out)
                self.assert_locked_and_clean(out)

    @unittest.expectedFailure
    def test_an_interrupted_cmake_download_leaves_no_partial_package_in_the_cache(self):
        # Low finding of the audit: locate_cmake removes its partial on every
        # failure it sees, and a signal is not one of them. The hidden file has
        # a new name each run, so nothing ever removes it.
        self.existing_identity()
        self.server.routes['/cmake.tar.gz'] = ('stall', STALLED_PACKAGE)
        self.library(self.server.base + '/cmake.tar.gz')
        proc = self.spawn('build-app.sh')
        self.wait_for_partial(self.cache, '.cmake.', proc)
        os.killpg(proc.pid, signal.SIGINT)
        code, out = self.finish(proc)
        self.assertNotEqual(code, 0, out)
        self.assertEqual(self.leftovers(self.cache), ['whisper-src'])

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


class BuildAppToTheEndAuditTests(BuildAppAuditTests):
    """build-app.sh past the whisper.cpp commit check, which a stubbed git answers.

    The executor's tests and the ones above all end inside build_whisper_static.
    These end after it returned: at the last line, and on a plain command that
    fails under `set -e`, which is where a CMAKE_WORK that lived only inside the
    function would no longer be seen by the EXIT trap.
    """

    # Only the methods below: the inherited ones already ran in the parent.
    test_an_interrupted_cmake_download_locks_the_keychain_and_removes_the_extraction_folder = None
    test_an_interrupted_cmake_download_leaves_no_partial_package_in_the_cache = None
    test_first_install_on_the_machine_with_a_failed_cmake_download_locks_and_leaves_no_key = None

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


class UpdateAuditTests(AuditCase):
    """scripts/update.sh, unchanged, running the changed scripts after its pull."""

    def setUp(self):
        super().setUp()
        self.env.update({
            'GIT_CONFIG_NOSYSTEM': '1',
            'GIT_AUTHOR_NAME': 'audit', 'GIT_AUTHOR_EMAIL': 'audit@example.invalid',
            'GIT_COMMITTER_NAME': 'audit', 'GIT_COMMITTER_EMAIL': 'audit@example.invalid',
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
