#!/usr/bin/env python3
"""The fourth source of scripts/fetch-model.sh, OpenAI's original converted on
this Mac, in the ways a run meets it that FetchModelTests does not walk.

Same ground rules as test-install-scripts.py, whose ScriptCase and the helpers
of FetchModelTests this file loads: copies of the scripts in a temporary folder
with a temporary HOME, the pinned addresses, sha256 and the openai/whisper
commit swapped in the copy, the system PATH plus stubs (df included), a server
on 127.0.0.1 and a stand-in ggml compiled here. Nothing here downloads from the
internet, and nothing reaches ~/.cache/whisper of the person running it.

Where a case needs curl to give up on a stalled transfer, the copy also has
`--speed-time 60` swapped for 2 seconds; the decision under test is what the
script does with curl's answer, not how long curl waits.
"""
import hashlib
import importlib.util
import os
from pathlib import Path
import shutil
import signal
import subprocess
import threading
import time
import unittest

SCRIPTS = Path(__file__).resolve().parent
_spec = importlib.util.spec_from_file_location('install_scripts', SCRIPTS / 'test-install-scripts.py')
base = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(base)

BASH = base.BASH
MODEL_NAME = base.MODEL_NAME
WAIT_CEILING = 30
SLOW_GIVE_UP = '--speed-limit 1 --speed-time 60'
FAST_GIVE_UP = '--speed-limit 1 --speed-time 2'
CONVERTER_PYTHON = '/usr/bin/python3'
INTERRUPTIONS = {
    'ctrl-c': signal.SIGINT,
    'terminal closed': signal.SIGHUP,
    'kill': signal.SIGTERM,
}


class ProbeHandler(base.Handler):
    def do_GET(self):
        spec = self.server.routes.get(self.path)
        kind = spec[0] if spec is not None else None
        if kind in ('headers then nothing', 'bytes then nothing'):
            # A 200 that stops: before its first byte, or after some.
            self.server.hits.append(self.path)
            body = spec[1]
            self.send_response(200)
            self.send_header('Content-Type', 'application/octet-stream')
            self.send_header('Content-Length', str(len(body)))
            self.end_headers()
            if kind == 'bytes then nothing':
                self.wfile.write(body[:len(body) // 2])
            self.wfile.flush()
            self.server.release.wait(WAIT_CEILING)
            self.close_connection = True
            return
        if kind == 'together':
            # Answers only once two clients ask, so two runs download at once
            # by construction.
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


class ProbeServer(base.Server):
    def __init__(self):
        self.httpd = base.http.server.ThreadingHTTPServer(('127.0.0.1', 0), ProbeHandler)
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


# The helpers of FetchModelTests (prepare_original, copy_blocked, the two
# assertions), without its tests, so they do not run twice.
FetchHelpers = type('FetchHelpers', (base.ScriptCase,), {
    name: value for name, value in vars(base.FetchModelTests).items()
    if not name.startswith('test_') and not name.startswith('__')})


class BlockedCase(FetchHelpers):
    def setUp(self):
        super().setUp()
        self.server = ProbeServer()
        self.addCleanup(self.server.close)

    def copy_probe(self, url, give_up_fast=False, interpreter=None, **kwargs):
        target = self.copy_blocked(url, **kwargs)
        if give_up_fast:
            self.assertEqual(base.swap(target, SLOW_GIVE_UP, FAST_GIVE_UP), 2)
        if interpreter is not None:
            # The converter runs under the Command Line Tools' Python by its
            # full path, so a stand-in for it goes into the copy, not the PATH.
            self.assertEqual(base.swap(target, CONVERTER_PYTHON, str(interpreter)), 1)
        return target

    def interpreter(self, body):
        """A stand-in for the converter's Python, outside the PATH."""
        path = self.root / 'interpreter/python3'
        base.write_executable(path, body)
        return path

    def previous(self, content=b'previous installation'):
        if self.dest.exists():
            self.dest.unlink()
        if content is not None:
            self.dest.parent.mkdir(parents=True, exist_ok=True)
            self.dest.write_bytes(content)
        return content

    def user_original(self):
        return self.home / '.cache/whisper/large-v3-turbo.pt'

    def spawn(self):
        self.check_stubs()
        return subprocess.Popen([BASH, str(self.repo / 'scripts/fetch-model.sh')], env=self.env,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True,
                                start_new_session=True)

    def finish(self, proc, ceiling=WAIT_CEILING):
        try:
            out, _ = proc.communicate(timeout=ceiling)
        except subprocess.TimeoutExpired:
            os.killpg(proc.pid, signal.SIGKILL)
            out, _ = proc.communicate()
            self.fail('the script did not end:\n' + out)
        return proc.returncode, base.re.sub(r'\x1b\[[0-9;]*m', '', out)

    def wait_for_bytes(self, folder, prefix, proc):
        deadline = time.monotonic() + WAIT_CEILING
        while time.monotonic() < deadline:
            if proc.poll() is not None:
                self.fail('the script ended before the phase began:\n' + proc.stdout.read())
            if folder.exists():
                for entry in folder.iterdir():
                    if entry.name.startswith(prefix) and entry.stat().st_size > 0:
                        return entry
            time.sleep(0.05)
        os.killpg(proc.pid, signal.SIGKILL)
        self.fail('no %s* with bytes in %s' % (prefix, folder))

    def assert_one_line(self, out, reason):
        line = [l for l in out.splitlines() if 'Hugging Face is out of reach' in l]
        self.assertEqual(len(line), 1, out)
        self.assertIn(reason, line[0])
        return line[0]


class HuggingFaceAnswersTests(BlockedCase):
    def test_a_stalled_hugging_face_is_judged_by_the_bytes_that_came(self):
        self.prepare_original()
        cases = {
            # name: (route, built from the original)
            'a 200 that never sends a byte': ('headers then nothing', True),
            'a 200 that stalls after some bytes': ('bytes then nothing', False),
        }
        for name, (kind, built) in cases.items():
            with self.subTest(name=name):
                previous = self.previous()
                shutil.rmtree(self.repo / '.cache', ignore_errors=True)
                self.server.hits.clear()
                self.server.routes['/model'] = (kind, base.FIXTURE)
                self.copy_probe(self.server.base + '/model', give_up_fast=True)
                code, out = self.run_blocked()
                if built:
                    self.assert_built_and_clean(code, out)
                    line = self.assert_one_line(out, 'too slow')
                    self.assertIn('1.6 GB', line)
                    self.assertEqual(self.original_hits(), [self.ORIGINAL_ROUTE])
                else:
                    self.assert_failed_cleanly(code, out, previous, run_again=True)
                    self.assertIn('does not block Hugging Face', out)
                    self.assertEqual(self.original_hits(), [], 'the 1.6 GB original came down')

    def test_a_server_error_an_empty_200_or_a_redirect_that_leads_nowhere_builds_from_the_original(self):
        self.prepare_original()
        cases = {
            # name: (routes, reason in the one line)
            '500': ({'/model': ('body', 500, b'oops\n', 'text/plain')}, 'returned error: 500'),
            '503': ({'/model': ('body', 503, b'busy\n', 'text/plain')}, 'returned error: 503'),
            'an empty 200': ({'/model': ('body', 200, b'', 'application/octet-stream')},
                             '0 bytes with another sha256'),
            'a redirect to an address that refuses': (
                {'/model': ('redirect', base.refused_url())}, 'Failed to connect'),
            'a redirect to an address that answers 404': (
                {'/model': ('redirect', '/second/nothing')}, 'returned error: 404'),
        }
        for name, (routes, reason) in cases.items():
            with self.subTest(name=name):
                self.previous(None)
                shutil.rmtree(self.repo / '.cache', ignore_errors=True)
                self.server.hits.clear()
                self.server.routes.pop('/model', None)
                for path, route in routes.items():
                    if route[0] == 'redirect' and route[1].startswith('/'):
                        route = ('redirect', self.server.base + route[1])
                    self.server.routes[path] = route
                self.copy_probe(self.server.base + '/model')
                code, out = self.run_blocked()
                self.assert_built_and_clean(code, out)
                self.assert_one_line(out, reason)
                self.assertEqual(self.original_hits(), [self.ORIGINAL_ROUTE])


class SpaceTests(BlockedCase):
    def test_with_the_original_on_this_mac_only_the_model_needs_space(self):
        """1 GB free: enough for the model (548 MB), not for the original too."""
        self.prepare_original()
        cases = {
            # name: (original already on this Mac, built)
            'the original on this Mac': (True, True),
            'the original still to download': (False, False),
        }
        for name, (on_this_mac, built) in cases.items():
            with self.subTest(name=name):
                previous = self.previous()
                shutil.rmtree(self.repo / '.cache', ignore_errors=True)
                user = self.user_original()
                if user.exists():
                    user.unlink()
                if on_this_mac:
                    user.parent.mkdir(parents=True, exist_ok=True)
                    user.write_bytes(self.original)
                self.df_available(1024 * 1024)
                self.server.hits.clear()
                self.copy_probe(base.refused_url())
                code, out = self.run_blocked()
                if built:
                    self.assert_built_and_clean(code, out)
                    self.assertEqual(user.read_bytes(), self.original)
                else:
                    self.assert_failed_cleanly(code, out, previous)
                    self.assertIn('not enough space', base.last_error(out))
                self.assertEqual(self.original_hits(), [])

    def test_a_cache_linked_to_another_volume_is_counted_on_that_volume(self):
        """.cache/ as a link into a folder that df puts on another volume: the
        original's 1.6 GB is counted there, and only the model's 548 MB where
        the model goes."""
        self.prepare_original()
        other = self.root / 'other-volume'
        cases = {
            # name: (KB free where the model goes, KB free on the other volume, built)
            'room on the other volume': (1024 * 1024, 2 * 1024 * 1024, True),
            'no room on the other volume': (10 * 1024 * 1024, 1024 * 1024, False),
        }
        for name, (model_kb, other_kb, built) in cases.items():
            with self.subTest(name=name):
                previous = self.previous()
                cache = self.repo / '.cache'
                if cache.is_symlink():
                    cache.unlink()
                shutil.rmtree(cache, ignore_errors=True)
                shutil.rmtree(other, ignore_errors=True)
                (other / 'cache').mkdir(parents=True)
                cache.symlink_to(other / 'cache')
                self.df_available(model_kb)
                (self.state / 'df-other').write_text('%s\n%d\n' % (other, other_kb))
                self.server.hits.clear()
                self.copy_probe(base.refused_url())
                code, out = self.run_blocked()
                self.assertTrue(cache.is_symlink(), 'the link went')
                if built:
                    self.assert_built_and_clean(code, out)
                    self.assertEqual(self.original_hits(), [self.ORIGINAL_ROUTE])
                else:
                    self.assert_failed_cleanly(code, out, previous)
                    tail = base.last_error(out)
                    self.assertIn('not enough space', tail)
                    self.assertIn('volume of %s' % cache, tail)
                    self.assertEqual(self.original_hits(), [])


class InterruptionTests(BlockedCase):
    def test_an_interrupted_original_download_leaves_nothing_and_the_next_run_builds(self):
        self.prepare_original()
        for name, sig in INTERRUPTIONS.items():
            with self.subTest(interruption=name):
                previous = self.previous()
                shutil.rmtree(self.repo / '.cache', ignore_errors=True)
                # Large enough that curl's write buffer reaches the file (half
                # of the few-KB checkpoint stays in it); it never completes,
                # so its checksum does not matter.
                self.server.routes[self.ORIGINAL_ROUTE] = ('bytes then nothing', b'PK' + b'\0' * 262144)
                self.copy_probe(base.refused_url())
                proc = self.spawn()
                self.wait_for_bytes(self.repo / '.cache', '.original.', proc)
                os.killpg(proc.pid, sig)
                code, out = self.finish(proc)
                self.assertNotEqual(code, 0, out)
                self.assertEqual(self.dest.read_bytes(), previous)
                self.assertEqual(self.leftovers(self.model_dir), [MODEL_NAME], out)
                self.assertEqual(self.leftovers(self.tmpdir), [], out)
                self.assertEqual(set(self.leftovers(self.repo / '.cache')) - {'whisper-repo'}, set(), out)
                self.server.routes[self.ORIGINAL_ROUTE] = ('body', 200, self.original,
                                                           'application/octet-stream')
                code, out = self.finish(self.spawn())
                self.assert_built_and_clean(code, out)

    def test_an_interrupted_conversion_keeps_the_checked_original_for_the_next_run(self):
        self.prepare_original()
        # Stands in for the converter: it starts the output and then takes its
        # time, so the run is caught mid-conversion.
        stub = self.interpreter('for last; do :; done\n'
                                'printf "half a model" > "$last"\n'
                                'exec /bin/sleep %d' % WAIT_CEILING)
        for name, sig in INTERRUPTIONS.items():
            with self.subTest(interruption=name):
                previous = self.previous()
                shutil.rmtree(self.repo / '.cache', ignore_errors=True)
                self.server.hits.clear()
                self.copy_probe(base.refused_url(), interpreter=stub)
                proc = self.spawn()
                self.wait_for_bytes(self.model_dir, '.model.', proc)
                os.killpg(proc.pid, sig)
                code, out = self.finish(proc)
                self.assertNotEqual(code, 0, out)
                self.assertEqual(self.dest.read_bytes(), previous)
                self.assertEqual(self.leftovers(self.model_dir), [MODEL_NAME], out)
                self.assertEqual(self.leftovers(self.tmpdir), [], out)
                kept = self.repo / '.cache/large-v3-turbo.pt'
                self.assertEqual(set(self.leftovers(self.repo / '.cache')) - {'whisper-repo'},
                                 {'large-v3-turbo.pt'}, out)
                self.assertEqual(kept.read_bytes(), self.original)
                self.copy_probe(base.refused_url())
                code, out = self.finish(self.spawn())
                self.assert_built_and_clean(code, out)
                self.assertEqual(self.original_hits(), [self.ORIGINAL_ROUTE], 'downloaded twice')

    def test_an_assets_folder_left_half_made_is_finished_by_the_next_run(self):
        self.prepare_original()
        identity = dict(self.env, GIT_AUTHOR_NAME='Test', GIT_AUTHOR_EMAIL='test@example.invalid',
                        GIT_COMMITTER_NAME='Test', GIT_COMMITTER_EMAIL='test@example.invalid')

        def initialized_only(folder):
            subprocess.run(['git', 'init', '-q', str(folder)], env=identity, check=True,
                           capture_output=True)

        def at_another_commit(folder):
            initialized_only(folder)
            (folder / 'old').write_text('a checkout from before\n')
            for args in (['add', '.'], ['commit', '-qm', 'old']):
                subprocess.run(['git', '-C', str(folder)] + args, env=identity, check=True,
                               capture_output=True)

        cases = {'initialized, nothing fetched': initialized_only,
                 'at another commit': at_another_commit}
        for name, prepare in cases.items():
            with self.subTest(name=name):
                self.previous(None)
                shutil.rmtree(self.repo / '.cache', ignore_errors=True)
                folder = self.repo / '.cache/whisper-repo'
                folder.mkdir(parents=True)
                prepare(folder)
                self.copy_probe(base.refused_url())
                code, out = self.run_blocked()
                self.assert_built_and_clean(code, out)
                head = subprocess.run(['git', '-C', str(folder), 'rev-parse', 'HEAD'], env=self.env,
                                      capture_output=True, text=True).stdout.strip()
                self.assertEqual(head, self.assets_commit)


class TogetherTests(BlockedCase):
    def test_two_runs_at_once_through_the_original_leave_the_pinned_model_and_nothing_else(self):
        """Both download the original at the same time. Whatever each says, the
        model is the pinned one, nothing temporary stays, and a run that fails
        says so with `error:`."""
        self.prepare_original()
        self.server.routes[self.ORIGINAL_ROUTE] = ('together', self.original)
        self.copy_probe(base.refused_url())
        first, second = self.spawn(), self.spawn()
        # Longer than the server waits for the second client, so a run that
        # never asks shows up in what the other one says, not as a hang.
        results = [self.finish(first, 2 * WAIT_CEILING), self.finish(second, 2 * WAIT_CEILING)]
        for code, out in results:
            if code != 0:
                self.assertIn('error: ', out)
        self.assertIn(0, [code for code, _ in results], results)
        self.assertEqual(hashlib.sha256(self.dest.read_bytes()).hexdigest(), self.built_sha)
        self.assertEqual(self.leftovers(self.model_dir), [MODEL_NAME])
        self.assertEqual(self.leftovers(self.tmpdir), [])
        self.assertEqual(self.leftovers(self.repo / '.cache'), ['whisper-repo'])


class PathAndPythonTests(BlockedCase):
    def move_to(self, repo_name, home_name):
        self.repo = self.root / repo_name
        (self.repo / 'scripts').mkdir(parents=True)
        self.home = self.root / home_name
        self.home.mkdir()
        self.env['HOME'] = str(self.home)
        self.model_dir = self.home / 'Library/Application Support/NeverType/models'
        self.dest = self.model_dir / MODEL_NAME

    def test_the_fourth_step_with_spaces_accents_ampersand_and_quotes_in_the_paths(self):
        self.move_to('Meu Repositório & "duplas" \'simples\'', 'Usuário Ação & "x" \'y\'')
        # TMPDIR without the slash at the end.
        self.env['TMPDIR'] = str(self.tmpdir)
        self.prepare_original()
        self.copy_probe(base.refused_url())
        code, out = self.run_blocked()
        self.assert_built_and_clean(code, out)

    def test_a_comma_in_the_clone_path_builds_the_model(self):
        """`-Wl,` splits its argument at commas, so the library goes to the
        linker by `-Xlinker`, which passes it whole."""
        self.move_to('projects, old', 'home, old')
        self.prepare_original()
        self.copy_probe(base.refused_url())
        code, out = self.run_blocked()
        self.assert_built_and_clean(code, out)
        self.assertEqual(self.original_hits(), [self.ORIGINAL_ROUTE])

    def test_the_converter_is_the_standard_library_whatever_sits_where_the_person_runs(self):
        """A pickle.py, a zipfile.py and a struct.py in the folder the person
        runs from and in a folder on PYTHONPATH, and PYTHONOPTIMIZE set: the
        model is still built with the pinned bytes and no such file runs."""
        self.prepare_original()
        marker = self.root / 'shadow-ran'
        shadows = self.root / 'on-pythonpath'
        shadows.mkdir()
        for folder in (self.repo, shadows):
            for module in ('pickle', 'zipfile', 'struct'):
                (folder / (module + '.py')).write_text(
                    'open(%r, "w").write("%s")\nraise SystemExit(3)\n' % (str(marker), module))
        self.env['PYTHONOPTIMIZE'] = '2'
        self.env['PYTHONPATH'] = str(shadows)
        self.copy_probe(base.refused_url())
        self.check_stubs()
        result = subprocess.run([BASH, 'scripts/fetch-model.sh'], env=self.env, cwd=str(self.repo),
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
        out = base.re.sub(r'\x1b\[[0-9;]*m', '', result.stdout)
        self.assertFalse(marker.exists(), 'a module from the working folder or PYTHONPATH ran: ' + out)
        self.assertEqual(result.returncode, 0, out)
        self.assertEqual(hashlib.sha256(self.dest.read_bytes()).hexdigest(), self.built_sha)
        for module in ('pickle', 'zipfile', 'struct'):
            (self.repo / (module + '.py')).unlink()
        self.assertEqual(self.leftovers(self.model_dir), [MODEL_NAME])

    def test_a_python3_on_the_path_that_does_not_run_changes_nothing(self):
        """A python3 first on the PATH that answers like a pyenv shim with no
        version set: the converter runs under the Command Line Tools' Python,
        and the model comes out."""
        self.prepare_original()
        base.write_executable(self.stubs / 'python3',
                              'echo "pyenv: python3: command not found" >&2\nexit 127')
        self.copy_probe(base.refused_url())
        code, out = self.run_blocked()
        self.assert_built_and_clean(code, out)
        self.assertNotIn('pyenv', out)

    def test_a_conversion_that_fails_keeps_the_checked_original_and_the_next_run_needs_no_download(self):
        """The converter's Python fails after the 1.6 GB: the run fails, the
        original stays checked in .cache/, and the next run, with a Python that
        runs, builds without downloading again."""
        self.prepare_original()
        previous = self.previous()
        broken = self.interpreter('echo "python3: cannot run" >&2\nexit 127')
        self.copy_probe(base.refused_url(), interpreter=broken)
        code, out = self.run_blocked()
        self.assert_failed_cleanly(code, out, previous, kept_original=True)
        self.assertIn('could not build the model', base.last_error(out))
        self.assertEqual(self.original_hits(), [self.ORIGINAL_ROUTE])
        self.copy_probe(base.refused_url())
        code, out = self.run_blocked()
        self.assert_built_and_clean(code, out)
        self.assertEqual(self.original_hits(), [self.ORIGINAL_ROUTE], 'downloaded twice')

    def test_an_original_on_this_mac_that_is_a_link_or_unreadable_is_left_as_it_is(self):
        self.prepare_original()
        elsewhere = self.root / 'elsewhere/large-v3-turbo.pt'
        elsewhere.parent.mkdir()
        elsewhere.write_bytes(self.original)
        user = self.user_original()
        user.parent.mkdir(parents=True)

        def link():
            user.symlink_to(elsewhere)

        def unreadable():
            user.write_bytes(self.original)
            user.chmod(0)
            self.addCleanup(user.chmod, 0o644)
            self.assertFalse(os.access(user, os.R_OK), 'the file is still readable')

        cases = {
            # name: (prepare, downloaded)
            'a link to a good original': (link, False),
            'a good original this user cannot read': (unreadable, True),
        }
        for name, (prepare, downloaded) in cases.items():
            with self.subTest(name=name):
                self.previous(None)
                shutil.rmtree(self.repo / '.cache', ignore_errors=True)
                if user.is_symlink() or user.exists():
                    user.chmod(0o644) if not user.is_symlink() else None
                    user.unlink()
                prepare()
                self.server.hits.clear()
                self.copy_probe(base.refused_url())
                code, out = self.run_blocked()
                self.assert_built_and_clean(code, out)
                self.assertEqual(self.original_hits(), [self.ORIGINAL_ROUTE] if downloaded else [])
                self.assertTrue(user.is_symlink() or user.exists(), 'the original on this Mac went')
                if name.startswith('a link'):
                    self.assertTrue(user.is_symlink())
                    self.assertEqual(elsewhere.read_bytes(), self.original)
                else:
                    user.chmod(0o644)
                    self.assertEqual(user.read_bytes(), self.original)


if __name__ == '__main__':
    unittest.main()
