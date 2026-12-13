#!/usr/bin/env python3
"""Simulated apt controls; no repositories or installed packages are changed."""
import contextlib
import importlib.util
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.dont_write_bytecode = True
SPEC = importlib.util.spec_from_file_location('runtime', Path(__file__).with_name('ci-install-runtime.py'))
runtime = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(runtime)
AZURE = 'http://azure.archive.ubuntu.com/ubuntu/'
ARCHIVE = 'https://archive.ubuntu.com/ubuntu/'
STANZA = ('Types: deb\nURIs: {uri}\nSuites: noble noble-updates noble-backports\n'
          'Components: main restricted universe multiverse\n'
          'Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg\n')
THIRD_PARTY = ('# Other stanzas are dropped, whatever fields they carry.\n'
               'Types: deb\nURIs:  https://third-party.invalid/repo\nSuites: stable\n testing\n'
               'Components: main\nTrusted: yes\nSigned-By: /etc/apt/keyrings/other.gpg\n')
SOURCE = STANZA + '\n' + THIRD_PARTY
ARCHIVE_STANZA = STANZA.format(uri=ARCHIVE)
INSTALL = ['install', '-y', '--no-install-recommends', 'libncurses6', 'libsctp1', 'libssl3']
ONLY = ['-o', 'Dir::Etc::sourcelist=TEMP/archive.sources', '-o', 'Dir::Etc::sourceparts=TEMP/parts']
FALLBACK_UPDATE = ONLY + ['-o', 'APT::Update::Error-Mode=any', '--no-list-cleanup', 'update']
FALLBACK_INSTALL = ONLY + INSTALL


class RuntimeProvisioningTest(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.apt = self.root / 'etc/apt'
        (self.apt / 'sources.list.d').mkdir(parents=True)
        self.source = self.apt / 'sources.list.d/ubuntu.sources'
        self.source.write_text(SOURCE.format(uri=AZURE))
        self.other = self.apt / 'sources.list.d/other.list'
        self.other.write_text('deb [signed-by=/other.gpg] https://other.invalid stable main\n')
        self.trace = self.root / 'calls.jsonl'
        binary = self.root / 'apt-get'
        # The stub records each argument list, the text of the source list it names
        # and the entries of the source parts directory it names.
        binary.write_text('''#!/usr/bin/env python3
import json, os, pathlib, sys
trace = pathlib.Path(os.environ['APT_TRACE'])
calls = trace.read_text().splitlines() if trace.exists() else []
def named(option):
    return [pathlib.Path(arg.split('=', 1)[1]) for arg in sys.argv if arg.startswith(option + '=')]
with trace.open('a') as output:
    output.write(json.dumps({'args': sys.argv[1:],
                             'lists': [path.read_text() if path.exists() else None
                                       for path in named('Dir::Etc::sourcelist')],
                             'parts': [sorted(os.listdir(path)) if path.is_dir() else None
                                       for path in named('Dir::Etc::sourceparts')]}) + '\\n')
if 'install' in sys.argv[1:] and os.environ.get('DEBIAN_FRONTEND') != 'noninteractive':
    sys.exit(98)
statuses = json.loads(os.environ['APT_STATUSES'])
sys.exit(statuses[len(calls)] if len(calls) < len(statuses) else 99)
''')
        binary.chmod(0o755)

    def provision(self, statuses, failure=None):
        """Runs the installer; returns argument lists with the temporary directory as TEMP."""
        self.output = io.StringIO()
        original = self.source.read_bytes() if self.source.exists() else None
        env = {'PATH': str(self.root) + os.pathsep + os.environ['PATH'],
               'APT_TRACE': str(self.trace), 'APT_STATUSES': json.dumps(statuses)}
        with patch.object(runtime, 'APT', self.apt), patch.dict(os.environ, env), contextlib.redirect_stdout(self.output):
            if failure:
                with self.assertRaises(failure):
                    runtime.main()
            else:
                runtime.main()
        self.assertEqual('deb [signed-by=/other.gpg] https://other.invalid stable main\n', self.other.read_text())
        self.assertEqual(original, self.source.read_bytes() if self.source.exists() else None)
        records = [json.loads(line) for line in self.trace.read_text().splitlines()]
        paths = {arg.split('=', 1)[1] for record in records for arg in record['args']
                 if arg.startswith('Dir::Etc::sourcelist=')}
        self.assertLessEqual(len(paths), 1)
        directories = [str(Path(path).parent) for path in paths]
        for directory in directories:
            self.assertFalse(Path(directory).exists())
            self.assertFalse(Path(directory).is_relative_to(self.apt))
        self.lists = [text for record in records for text in record['lists']]
        self.assertEqual([[] for record in records if record['parts']],
                         [parts for record in records for parts in record['parts']])
        return [[arg.replace(directories[0], 'TEMP') if directories else arg for arg in record['args']]
                for record in records]

    def test_primary_success_does_not_read_or_change_sources(self):
        self.source.unlink()
        calls = self.provision([0, 0])
        self.assertEqual([['update'], INSTALL], calls)
        self.assertEqual([], self.lists)
        self.assertNotIn('fallback', self.output.getvalue())

    def test_fallback_update_and_install_name_only_the_temporary_archive_list(self):
        calls = self.provision([0, 100, 0, 0])
        self.assertEqual([['update'], INSTALL, FALLBACK_UPDATE, FALLBACK_INSTALL], calls)
        self.assertEqual([ARCHIVE_STANZA, ARCHIVE_STANZA], self.lists)
        self.assertIn('apt exit 100', self.output.getvalue())

    def test_third_party_stanzas_of_ubuntu_sources_are_not_read(self):
        security = STANZA.format(uri='http://archive.ubuntu.com/ubuntu').replace(
            'noble noble-updates noble-backports', 'noble-security')
        self.source.write_text(STANZA.format(uri=AZURE) + '\n\n\n' + THIRD_PARTY + '\n\n'
                               + security + '\n' + THIRD_PARTY.replace('third-party', 'another'))
        calls = self.provision([100, 0, 0])
        self.assertEqual([['update'], FALLBACK_UPDATE, FALLBACK_INSTALL], calls)
        expected = ARCHIVE_STANZA + '\n' + security.replace('http://archive.ubuntu.com/ubuntu', ARCHIVE)
        self.assertEqual([expected, expected], self.lists)

    def test_unrelated_uri_mixed_into_an_official_stanza_is_omitted(self):
        for uris in (AZURE + ' https://third-party.invalid/repo',
                     'https://third-party.invalid/repo  ' + ARCHIVE + ' ' + AZURE):
            with self.subTest(uris=uris):
                self.trace.unlink(missing_ok=True)
                self.source.write_text(SOURCE.format(uri=uris))
                calls = self.provision([100, 0, 0])
                self.assertEqual([['update'], FALLBACK_UPDATE, FALLBACK_INSTALL], calls)
                self.assertEqual([ARCHIVE_STANZA, ARCHIVE_STANZA], self.lists)

    def test_generated_stanza_uses_only_validated_tokens(self):
        self.source.write_bytes(('# Comment\n' + SOURCE.format(uri=AZURE).replace('Types: deb', 'Types:\tdeb-src deb')
                                 .replace('Suites: ', 'Suites:  ')).replace('\n', '\r\n').encode())
        self.assertEqual([['update'], FALLBACK_UPDATE, FALLBACK_INSTALL], self.provision([100, 0, 0]))
        expected = ARCHIVE_STANZA.replace('Types: deb', 'Types: deb deb-src')
        self.assertEqual([expected, expected], self.lists)

    def test_observed_mirror_file_form_and_primary_refresh_failure(self):
        self.source.write_text(SOURCE.format(uri='mirror+file:/etc/apt/apt-mirrors.txt'))
        mirrors = self.apt / 'apt-mirrors.txt'
        original = ('http://azure.archive.ubuntu.com/ubuntu/\tpriority:1\n'
                    'https://archive.ubuntu.com/ubuntu/\tpriority:2\n'
                    'https://security.ubuntu.com/ubuntu/\tpriority:3\n')
        mirrors.write_text(original)
        calls = self.provision([100, 0, 0])
        self.assertEqual([['update'], FALLBACK_UPDATE, FALLBACK_INSTALL], calls)
        self.assertEqual([ARCHIVE_STANZA, ARCHIVE_STANZA], self.lists)
        self.assertEqual(original, mirrors.read_text())

    def test_failed_fresh_refresh_never_attempts_cached_install(self):
        calls = self.provision([100, 100], subprocess.CalledProcessError)
        self.assertEqual([['update'], FALLBACK_UPDATE], calls)

    def test_failed_final_install_does_not_repeat_fallback(self):
        calls = self.provision([100, 0, 100], subprocess.CalledProcessError)
        self.assertEqual([['update'], FALLBACK_UPDATE, FALLBACK_INSTALL], calls)
        self.assertEqual(1, self.output.getvalue().count('Retrying runtime provisioning once'))

    def test_unsupported_sources_refuse_without_mutation_or_install(self):
        for uri in ('https://other.invalid/ubuntu/', 'http://azure.archive.ubuntu.com.evil/ubuntu/',
                    'http://archive.ubuntu.com/other/', 'mirror+file:/tmp/other-mirrors.txt',
                    'mirror+file:/etc/apt/apt-mirrors.txt'):
            with self.subTest(uri=uri):
                self.trace.unlink(missing_ok=True)
                self.source.write_text(SOURCE.format(uri=uri))
                (self.apt / 'apt-mirrors.txt').write_text('https://other.invalid/ubuntu/\n')
                calls = self.provision([100], ValueError)
                self.assertEqual([['update']], calls)
                self.assertNotIn('Retrying', self.output.getvalue())

    def test_continued_uris_refuse_unchanged_before_fallback(self):
        for continuation in (' https://other.invalid/ubuntu/',
                             '\thttps://other.invalid/ubuntu/',
                             '# An intervening comment\n https://other.invalid/ubuntu/'):
            with self.subTest(continuation=continuation):
                self.trace.unlink(missing_ok=True)
                self.source.write_text(SOURCE.format(uri=AZURE + '\n' + continuation))
                self.assertEqual([['update']], self.provision([100], ValueError))
                self.assertNotIn('Retrying', self.output.getvalue())

    def test_official_uri_only_on_a_continuation_refuses_with_another_official_stanza(self):
        hidden = STANZA.format(uri='https://third-party.invalid/repo\n ' + AZURE).replace(
            'noble noble-updates noble-backports', 'noble-security')
        self.source.write_text(STANZA.format(uri=AZURE) + '\n' + hidden)
        self.assertEqual([['update']], self.provision([100], ValueError))
        self.assertNotIn('Retrying', self.output.getvalue())

    def test_disabled_repeated_or_comment_only_official_source_refuses_unchanged(self):
        for original in ('Enabled: no\n' + SOURCE.format(uri=AZURE),
                         SOURCE + 'Enabled : no\n',
                         SOURCE.format(uri=AZURE + '\nuris: https://other.invalid/ubuntu/'),
                         SOURCE.format(uri=AZURE + '\nURIs : https://third-party.invalid/repo'),
                         SOURCE.format(uri=AZURE + '\nURIS\t:https://third-party.invalid/repo'),
                         '# URIs: ' + AZURE + '\n' + SOURCE.format(uri='https://other.invalid/')):
            with self.subTest(source=original):
                self.trace.unlink(missing_ok=True)
                self.source.write_text(original.format(uri=AZURE))
                self.assertEqual([['update']], self.provision([100], ValueError))
                self.assertNotIn('Retrying', self.output.getvalue())

    def test_whitespace_only_line_refuses_before_apt(self):
        # Apt reads such a line as a continuation, so it does not end the stanza.
        for original in (SOURCE.format(uri=AZURE).replace('\nSigned-By', '\n \nSigned-By', 1),
                         SOURCE.format(uri=AZURE).replace('\nSigned-By', '\n\t\nSigned-By', 1),
                         STANZA.format(uri=AZURE) + ' \n' + THIRD_PARTY):
            with self.subTest(source=original):
                self.trace.unlink(missing_ok=True)
                self.source.write_text(original)
                self.assertEqual([['update']], self.provision([100], ValueError))
                self.assertNotIn('Retrying', self.output.getvalue())

    def test_bytes_outside_the_four_line_forms_refuse_before_apt(self):
        official = SOURCE.format(uri=AZURE)
        for original in (official.replace('URIs: ', 'URIs: \f').encode(),
                         official.replace('URIs: ', 'URIs: \v').encode(),
                         official.replace('URIs:', 'URIs\N{NO-BREAK SPACE}:').encode(),
                         official.replace(AZURE, AZURE + '\N{NO-BREAK SPACE}https://third-party.invalid/').encode(),
                         b'# comment\r' + official.encode(),
                         official.replace('Types', 'Types\x00').encode(),
                         official.replace('Types:', ' Types:').encode(),
                         official.replace('URIs: ', 'URIs:  ').replace('\n', '\r\n').replace('\r\nSuites', '\nSuites\r').encode()):
            with self.subTest(source=original):
                self.trace.unlink(missing_ok=True)
                self.source.write_bytes(original)
                self.assertEqual([['update']], self.provision([100], ValueError))
                self.assertNotIn('Retrying', self.output.getvalue())

    def test_official_stanza_outside_the_generated_shape_refuses_before_apt(self):
        official = STANZA.format(uri=AZURE)
        for original in (official + 'Trusted: yes\n',
                         official.replace('Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg\n', ''),
                         official.replace('/usr/share/', 'usr/share/'),
                         official.replace('.gpg', '.gpg /etc/apt/keyrings/other.gpg'),
                         official.replace('/usr/share/keyrings/', '/usr/share/key rings/'),
                         official.replace('Types: deb', 'Types: deb rpm'),
                         official.replace('noble-backports', 'noble-backports;x'),
                         official.replace('main restricted', 'Main restricted'),
                         official.replace('Suites: noble', 'Suites: noble\n')):
            with self.subTest(source=original):
                self.trace.unlink(missing_ok=True)
                self.source.write_text(original + '\n' + THIRD_PARTY)
                self.assertEqual([['update']], self.provision([100], ValueError))
                self.assertNotIn('Retrying', self.output.getvalue())

    def test_unsupported_legacy_layout_is_not_rewritten(self):
        self.source.unlink()
        legacy = self.apt / 'sources.list'
        original = 'deb ' + AZURE + ' noble main\n'
        legacy.write_text(original)
        self.assertEqual([['update']], self.provision([100], ValueError))
        self.assertEqual(original, legacy.read_text())

    # Launch the real __main__ entry point, changing only the canonical
    # test root. The subprocess never reads or writes the live apt tree.
    def cli(self, statuses, *, unreadable=None, broken_diagnostic=False):
        self.trace.unlink(missing_ok=True)
        program = self.root / 'ci-install-runtime.py'
        source = Path(SPEC.origin).read_text()
        program.write_text(source.replace("APT = Path('/etc/apt')", f"APT = Path({str(self.apt)!r})", 1))
        driver = """
import json
from pathlib import Path
import runpy
import sys
from unittest.mock import patch
original_read = Path.read_bytes
def read_bytes(path):
    if str(path) == sys.argv[2]:
        raise PermissionError("SyntheticRawException SecretReadPath")
    return original_read(path)
def broken(*args, **kwargs):
    raise ValueError("SyntheticRawException SecretDiagnostic")
with patch.object(Path, "read_bytes", read_bytes):
    if sys.argv[3] == "True":
        with patch.object(json, "dumps", broken):
            runpy.run_path(sys.argv[1], run_name="__main__")
    else:
        runpy.run_path(sys.argv[1], run_name="__main__")
"""
        def snapshot():
            return {p.relative_to(self.apt): p.read_bytes() for p in self.apt.rglob('*') if p.is_file()}
        before = snapshot()
        env = os.environ | {'PATH': str(self.root) + os.pathsep + os.environ['PATH'],
                            'APT_TRACE': str(self.trace), 'APT_STATUSES': json.dumps(statuses)}
        result = subprocess.run([sys.executable, '-c', driver, str(program), str(unreadable),
                                 str(broken_diagnostic)], env=env, capture_output=True, text=True)
        self.assertEqual(before, snapshot())
        records = [json.loads(line) for line in self.trace.read_text().splitlines()]
        paths = {arg.split('=', 1)[1] for record in records for arg in record['args']
                 if arg.startswith('Dir::Etc::sourcelist=')}
        self.assertLessEqual(len(paths), 1)
        directories = [str(Path(path).parent) for path in paths]
        for directory in directories:
            self.assertFalse(Path(directory).exists())
            self.assertFalse(Path(directory).is_relative_to(self.apt))
        self.assertTrue(all(parts == [] for record in records for parts in record['parts']))
        self.lists = [text for record in records for text in record['lists']]
        calls = [[arg.replace(directories[0], 'TEMP') if directories else arg for arg in record['args']]
                 for record in records]
        return result, calls

    def assert_cli_refusal(self, category, facts, *, unreadable=None, broken_diagnostic=False,
                           statuses=(100,), calls=None):
        result, argv = self.cli(statuses, unreadable=unreadable, broken_diagnostic=broken_diagnostic)
        output = result.stdout + result.stderr
        self.assertEqual(1, result.returncode, output)
        self.assertEqual([['update']] if calls is None else calls, argv)
        self.assertIn('Runtime provisioning failed: unsupported Ubuntu source: ' + category, result.stderr)
        self.assertNotIn('Retrying', output)
        self.assertLessEqual(len(output.encode('utf-8')), 4096)
        self.assertNotIn(str(self.root), output)
        for marker in ('SecretUser', 'SecretPass', 'SecretHost', 'SecretQuery', 'SecretFragment',
                       'SecretPath', 'SecretField', 'SecretReadPath', 'SecretDiagnostic',
                       'SyntheticRawException', 'Traceback', 'PermissionError'):
            self.assertNotIn(marker, output)
        lines = [line.removeprefix('Runtime source diagnostic: ') for line in result.stderr.splitlines()
                 if line.startswith('Runtime source diagnostic: ')]
        self.assertEqual(1, len(lines), output)
        actual = json.loads(lines[0])
        for name, count in facts.items():
            self.assertEqual(count, actual.get(name), output)
        return actual

    def test_cli_canonical_missing_unreadable_malformed(self):
        self.source.unlink()
        self.assert_cli_refusal('canonical source missing', {'canonical_missing': 1})
        self.source.write_text(STANZA.format(uri=AZURE))
        self.assert_cli_refusal('canonical source unreadable', {'canonical_unreadable': 1},
                                unreadable=self.source)
        self.source.write_bytes(b'SecretField: \x00SecretPath')
        self.assert_cli_refusal('canonical source has a non-ASCII or control byte',
                                {'canonical_malformed': 1})
        self.source.write_text('SecretField: value\nSecretField: SecretPath\n')
        self.assert_cli_refusal('repeated field', {'canonical_malformed': 1})

    def test_cli_mirror_missing_unreadable_malformed(self):
        self.source.write_text(STANZA.format(uri=runtime.MIRROR))
        mirror = self.apt / 'apt-mirrors.txt'
        designated = {'designated_mirror_uri': 1}
        self.assert_cli_refusal('mirror source missing', designated | {'mirror_missing': 1})
        mirror.write_text(AZURE)
        self.assert_cli_refusal('mirror source unreadable', designated | {'mirror_unreadable': 1},
                                unreadable=mirror)
        mirror.write_bytes(b'SecretHost\x00SecretPath')
        self.assert_cli_refusal('mirror source has a non-ASCII or control byte',
                                designated | {'mirror_malformed': 1})

    def test_cli_missing_and_empty_uri_fields(self):
        for field, fact in (('', 'missing_uri_field'), ('URIs: \n', 'empty_uri_field')):
            with self.subTest(fact=fact):
                self.source.write_text(STANZA.format(uri=AZURE).replace(f'URIs: {AZURE}\n', field))
                self.assert_cli_refusal('no recognized official URI', {fact: 1, 'inspected_stanza': 1})

    def test_cli_empty_and_unrecognized_mirror_entries(self):
        self.source.write_text(STANZA.format(uri=runtime.MIRROR))
        mirror = self.apt / 'apt-mirrors.txt'
        mirror.write_text(' \t\n')
        self.assert_cli_refusal('no recognized official URI',
                                {'designated_mirror_uri': 1, 'empty_mirror_entries': 1})
        mirror.write_text('https://SecretUser:SecretPass@SecretHost.invalid/SecretPath?SecretQuery#SecretFragment\n')
        self.assert_cli_refusal('no recognized official URI',
                                {'designated_mirror_uri': 1, 'unrecognized_mirror_entry': 1, 'unknown_http_host': 1})

    def test_cli_unknown_uri_classes_and_redacted_values(self):
        for uri, fact in (
            ('https://SecretUser:SecretPass@SecretHost.invalid/SecretPath?SecretQuery#SecretFragment',
             'unknown_http_host'),
            ('https://archive.ubuntu.com/SecretPath?SecretQuery#SecretFragment', 'unrecognized_official_host_form'),
            ('https://archive.ubuntu.com:443/ubuntu/', 'unrecognized_official_host_form'),
            ('https://SecretUser:SecretPass@azure.archive.ubuntu.com/ubuntu/', 'unrecognized_official_host_form'),
            ('https://[SecretHost/SecretPath', 'unknown_uri_form'),
            ('mirror+file:/SecretPath', 'unknown_uri_form'),
        ):
            with self.subTest(fact=fact):
                self.source.write_text(STANZA.format(uri=uri))
                self.assert_cli_refusal('no recognized official URI', {fact: 1})

    def test_cli_recognized_stanza_shapes_and_large_counts(self):
        self.source.write_text(STANZA.format(uri=AZURE) + 'SecretField: SecretPath\n')
        self.assert_cli_refusal('official stanza fields other than Types, URIs, Suites, Components and Signed-By',
                                {'recognized_direct_uri': 1, 'rejected_stanza_shape': 1})
        self.source.write_text(STANZA.format(uri=runtime.MIRROR) + 'SecretField: SecretPath\n')
        (self.apt / 'apt-mirrors.txt').write_text(AZURE)
        self.assert_cli_refusal('official stanza fields other than Types, URIs, Suites, Components and Signed-By',
                                {'designated_mirror_uri': 1, 'recognized_mirror_entry': 1,
                                 'rejected_stanza_shape': 1})
        self.source.write_text('URIs: ' + 'https://SecretHost.invalid/SecretPath ' * 12000)
        facts = self.assert_cli_refusal('no recognized official URI', {'unknown_http_host': 9999})
        self.assertTrue(all(type(count) is int and 0 <= count <= 9999 for count in facts.values()))
        self.source.write_bytes(b'SecretField: ' + b'SecretPath' * 100000 + b'\x00')
        self.assert_cli_refusal('canonical source has a non-ASCII or control byte', {'canonical_malformed': 1})

    def test_cli_continued_and_invalid_official_stanza_branches(self):
        official = STANZA.format(uri=AZURE)
        for text, reason, expected in (
            (official.replace(f"URIs: {AZURE}", f"URIs: {AZURE}\n SecretPath"),
             "continued URIs field", {"rejected_stanza_shape": 1}),
            (official.replace("Suites: noble", "Suites: noble\n SecretPath"),
             "continued field in an official stanza", {"recognized_direct_uri": 1, "rejected_stanza_shape": 1}),
            (official.replace("Types: deb", "Types: SecretField"),
             "official stanza types other than deb and deb-src", {"recognized_direct_uri": 1, "rejected_stanza_shape": 1}),
            (official.replace("noble-backports", "SecretField;"),
             "official stanza suite or component token", {"recognized_direct_uri": 1, "rejected_stanza_shape": 1}),
            (official.replace("universe", "SecretField;"),
             "official stanza suite or component token", {"recognized_direct_uri": 1, "rejected_stanza_shape": 1}),
            (official.replace("/usr/share/keyrings/ubuntu-archive-keyring.gpg", "SecretPath"),
             "official stanza Signed-By is not one absolute keyring path",
             {"recognized_direct_uri": 1, "rejected_stanza_shape": 1}),
            ("Enabled: no\n" + official, "explicit Enabled field", {"canonical_malformed": 1}),
            (" SecretField\n" + official, "malformed continuation line", {"canonical_malformed": 1}),
            ("SecretField\n" + official, "line is not a comment, continuation or field", {"canonical_malformed": 1}),
        ):
            with self.subTest(reason=reason):
                self.source.write_text(text)
                self.assert_cli_refusal(reason, expected)

    def test_cli_refusal_after_failed_primary_install(self):
        self.source.write_text(STANZA.format(uri="https://SecretHost.invalid/SecretPath"))
        self.assert_cli_refusal("no recognized official URI", {"unknown_http_host": 1},
                                statuses=(0, 100), calls=[["update"], INSTALL])

    def test_cli_diagnostic_failure_retains_original_refusal(self):
        self.source.write_text(STANZA.format(uri='https://SecretHost.invalid/SecretPath'))
        facts = self.assert_cli_refusal('no recognized official URI', {'diagnostic_unavailable': True},
                                        broken_diagnostic=True)
        self.assertEqual({'diagnostic_unavailable': True}, facts)

    def test_cli_success_does_not_emit_diagnostics(self):
        self.source.unlink()
        result, calls = self.cli([0, 0])
        self.assertEqual(0, result.returncode, result.stdout + result.stderr)
        self.assertEqual([['update'], INSTALL], calls)
        self.assertNotIn('Runtime source diagnostic:', result.stdout + result.stderr)
        for uri in (AZURE, runtime.MIRROR):
            with self.subTest(uri=uri):
                self.source.write_text(STANZA.format(uri=uri))
                (self.apt / 'apt-mirrors.txt').write_text(AZURE)
                result, calls = self.cli([0, 100, 0, 0])
                self.assertEqual(0, result.returncode, result.stdout + result.stderr)
                self.assertEqual([['update'], INSTALL, FALLBACK_UPDATE, FALLBACK_INSTALL], calls)
                self.assertEqual([ARCHIVE_STANZA, ARCHIVE_STANZA], self.lists)
                self.assertNotIn('Runtime source diagnostic:', result.stdout + result.stderr)



if __name__ == '__main__':
    unittest.main()
