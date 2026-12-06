#!/usr/bin/env python3
"""One official-archive fallback for the hosted Ubuntu runtime libraries."""
from collections import Counter
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from urllib.parse import urlsplit

APT = Path('/etc/apt')
ARCHIVE = 'https://archive.ubuntu.com/ubuntu/'
OFFICIAL = re.compile(r'https?://(?:azure\.archive\.ubuntu\.com|archive\.ubuntu\.com)/ubuntu/?\Z')
MIRROR = 'mirror+file:/etc/apt/apt-mirrors.txt'
PACKAGES = ['libncurses6', 'libsctp1', 'libssl3']
# The four line forms accepted in ubuntu.sources; anything else is refused.
COMMENT = re.compile(r'#[ -~]*')
CONTINUATION = re.compile(r'[ \t][ -~]*')
FIELD = re.compile(r'([A-Za-z][A-Za-z0-9-]*):[ \t]?[ -~]*')
TOKEN = re.compile(r'[a-z0-9][a-z0-9.+-]*')
KEYRING = re.compile(r'/[A-Za-z0-9._/-]+')
OFFICIAL_FIELDS = {'types', 'uris', 'suites', 'components', 'signed-by'}


class SourceRefusal(ValueError):
    """A fixed public reason, separate from any underlying exception text."""

    def __init__(self, reason, detail=None):
        self.reason = reason
        super().__init__(reason if detail is None else detail)


def unsupported(reason, detail=None):
    return SourceRefusal('unsupported Ubuntu source: ' + reason, detail)


def observed(facts, category):
    # Saturate counters; no field value or input-derived key enters the facts.
    facts[category] = min(9999, facts[category] + 1)


def ascii_text(path, role, facts):
    # Bytes, so no newline translation: LF, or CRLF with no bare CR left; tab is
    # the only other control byte accepted, and only where a line form allows it.
    try:
        data = path.read_bytes().replace(b'\r\n', b'\n')
    except FileNotFoundError as error:
        observed(facts, role + '_missing')
        raise unsupported(role + ' source missing', error) from None
    except OSError as error:
        observed(facts, role + '_unreadable')
        raise unsupported(role + ' source unreadable', error) from None
    if re.search(rb'[^\t\n -~]', data):
        observed(facts, role + '_malformed')
        raise unsupported(role + ' source has a non-ASCII or control byte')
    return data.decode('ascii')


def observe_unknown(uri, facts):
    # Categorize, never admit by this classification or retain input text.
    host = None
    if uri.startswith(('http://', 'https://')):
        try:
            host = urlsplit(uri).hostname
        except ValueError:
            # A malformed authority is an unknown form, never an admission.
            pass
    if host in {'archive.ubuntu.com', 'azure.archive.ubuntu.com'}:
        observed(facts, 'unrecognized_official_host_form')
    elif host:
        observed(facts, 'unknown_http_host')
    else:
        observed(facts, 'unknown_uri_form')


def official(uri, facts):
    if uri == MIRROR:
        observed(facts, 'designated_mirror_uri')
        # Preserve the existing short-circuit recognition of mirror lines.
        entries = ascii_text(APT / 'apt-mirrors.txt', 'mirror', facts).split('\n')
        found_entry = False
        for line in entries:
            if not line.strip(' \t'):
                continue
            found_entry = True
            candidate = re.findall(r'[!-~]+', line)[0]
            if OFFICIAL.fullmatch(candidate):
                observed(facts, 'recognized_mirror_entry')
                return True
            observed(facts, 'unrecognized_mirror_entry')
            observe_unknown(candidate, facts)
        if not found_entry:
            observed(facts, 'empty_mirror_entries')
        return False
    if OFFICIAL.fullmatch(uri):
        observed(facts, 'recognized_direct_uri')
        return True
    observe_unknown(uri, facts)
    return False


def parse_stanzas(text):
    """Returns each stanza as {lowercase field name: [tokens, continued]}."""
    stanzas, fields, last = [], {}, None
    for line in text.split('\n') + ['']:
        if not line:  # an empty line separates stanzas
            if fields:
                stanzas.append(fields)
            fields, last = {}, None
        elif line[0] == '#':
            if not COMMENT.fullmatch(line):
                raise unsupported('malformed comment line')
        elif line[0] in ' \t':
            if not CONTINUATION.fullmatch(line) or last is None:
                raise unsupported('malformed continuation line')
            fields[last][1] = True
        else:
            match = FIELD.fullmatch(line)
            if not match:
                raise unsupported('line is not a comment, continuation or field')
            last = match[1].lower()  # apt compares field names ASCII-case-insensitively
            if last in fields:
                raise unsupported('repeated field', f'repeated {match[1]} field')
            if last == 'enabled':
                raise unsupported('explicit Enabled field')
            fields[last] = [re.findall(r'[!-~]+', line[match.end(1) + 1:]), False]
    return stanzas


def archive_sources(facts):
    # Ubuntu 24.04's canonical deb822 source only: no arbitrary repository scan,
    # URI substring replacement, legacy source parser or mirror discovery. No input
    # text is copied: each stanza with an official URI is generated from validated
    # tokens with the archive as its only URI, and every other stanza is dropped.
    generated = []
    text = ascii_text(APT / 'sources.list.d/ubuntu.sources', 'canonical', facts)
    try:
        stanzas = parse_stanzas(text)
    except SourceRefusal:
        observed(facts, 'canonical_malformed')
        raise
    # A continued URIs field could hide an official URI, so it refuses the whole
    # source before any stanza is dropped.
    if any(stanza.get('uris', [[], False])[1] for stanza in stanzas):
        observed(facts, 'rejected_stanza_shape')
        raise unsupported('continued URIs field')
    for stanza in stanzas:
        observed(facts, 'inspected_stanza')
        if 'uris' not in stanza:
            observed(facts, 'missing_uri_field')
        elif not stanza['uris'][0]:
            observed(facts, 'empty_uri_field')
        if not any(official(uri, facts) for uri in stanza.get('uris', [[]])[0]):
            continue
        if set(stanza) != OFFICIAL_FIELDS:
            observed(facts, 'rejected_stanza_shape')
            raise unsupported('official stanza fields other than Types, URIs, Suites, Components and Signed-By')
        if any(continued for _, continued in stanza.values()):
            observed(facts, 'rejected_stanza_shape')
            raise unsupported('continued field in an official stanza')
        types = stanza['types'][0]
        suites = stanza['suites'][0]
        components = stanza['components'][0]
        keyring = stanza['signed-by'][0]
        if not types or not set(types) <= {'deb', 'deb-src'}:
            observed(facts, 'rejected_stanza_shape')
            raise unsupported('official stanza types other than deb and deb-src')
        if not suites or not components or not all(TOKEN.fullmatch(token) for token in suites + components):
            observed(facts, 'rejected_stanza_shape')
            raise unsupported('official stanza suite or component token')
        if len(keyring) != 1 or not KEYRING.fullmatch(keyring[0]):
            observed(facts, 'rejected_stanza_shape')
            raise unsupported('official stanza Signed-By is not one absolute keyring path')
        generated.append('\n'.join([
            'Types: ' + ' '.join(kind for kind in ('deb', 'deb-src') if kind in types),
            'URIs: ' + ARCHIVE,
            'Suites: ' + ' '.join(suites),
            'Components: ' + ' '.join(components),
            'Signed-By: ' + keyring[0]]))
    if not generated:
        raise unsupported('no recognized official URI')
    return '\n\n'.join(generated) + '\n'


def install(options=()):
    subprocess.run(['apt-get', *options, 'install', '-y', '--no-install-recommends', *PACKAGES],
                   env=os.environ | {'DEBIAN_FRONTEND': 'noninteractive'}, check=True)


def main(facts=None):
    if facts is None:
        facts = Counter()
    try:
        subprocess.run(['apt-get', 'update'], check=True)
        install()
        return
    except subprocess.CalledProcessError as error:
        print(f'Primary runtime provisioning failed (apt exit {error.returncode}); '
              'checking official Ubuntu archive fallback', flush=True)
    sources = archive_sources(facts)
    print('Retrying runtime provisioning once through archive.ubuntu.com', flush=True)
    with tempfile.TemporaryDirectory() as directory:
        sourcelist = Path(directory) / 'archive.sources'
        sourcelist.write_text(sources)
        parts = Path(directory) / 'parts'
        parts.mkdir()
        # apt.conf(5): Dir::Etc::sourcelist names the only main list (apt parses a
        # .sources main list as deb822) and Dir::Etc::sourceparts names an empty
        # directory instead of sources.list.d ("-" would resolve to /etc/apt/-/),
        # so third-party repositories cannot fail the fallback.
        only = ['-o', f'Dir::Etc::sourcelist={sourcelist}', '-o', f'Dir::Etc::sourceparts={parts}']
        # Ordinary update may exit zero with stale indexes after download failures;
        # --no-list-cleanup keeps the cached indexes of the sources not read here.
        subprocess.run(['apt-get', *only, '-o', 'APT::Update::Error-Mode=any', '--no-list-cleanup',
                        'update'], check=True)
        install(only)


def diagnostic(facts):
    # Fixed keys and saturated integer counts keep this well under 4 KiB.
    return json.dumps(dict(facts), sort_keys=True, separators=(',', ':'))


def cli():
    facts = Counter()
    try:
        main(facts)
    except SourceRefusal as error:
        # The original refusal is emitted even if constructing diagnostics fails.
        print(f'Runtime provisioning failed: {error.reason}', file=sys.stderr)
        try:
            message = diagnostic(facts)
            if len(message.encode('utf-8')) > 3500:
                raise ValueError('diagnostic exceeds bound')
        except Exception:
            message = '{"diagnostic_unavailable":true}'
        print('Runtime source diagnostic: ' + message, file=sys.stderr)
        return 1
    except subprocess.CalledProcessError as error:
        print(f'Runtime provisioning failed: apt exit {error.returncode}', file=sys.stderr)
        return 1
    except (OSError, ValueError):
        print('Runtime provisioning failed: local runtime provisioning error', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(cli())
