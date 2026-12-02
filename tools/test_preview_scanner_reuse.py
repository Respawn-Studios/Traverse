#!/usr/bin/env python3
"""Local Preview packaging and publication controls with generated bundles."""
from __future__ import annotations

import errno
import hashlib
import json
import os
from pathlib import Path
import plistlib
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True
import dev
import install_preview
import preview
import upgrade_preview
from distribution import helper_symbols


class PreviewScannerReuseTests(unittest.TestCase):
    def setUp(self):
        parent = dev.local_directory('test-fixtures')
        self.temporary = tempfile.TemporaryDirectory(prefix='preview-controls-', dir=parent)
        self.root = Path(self.temporary.name)
        self.addCleanup(self.finish_fixture)
        self.signer = '3FAFAC05E68A576A7D23B1DF71A939955375ECAD'
        self.team = 'CDLNJRG82U'
        self.profile = '1C04223A-4025-4F1C-ABFE-001CBA2928BA'
        self.proof = dict(input=dict(schema=4, sources={'main.rs': 'source-sha'}), binary_sha256='unsigned-sha')
        self.donor = self.root / 'Installed.app'
        self.helper = self.donor / 'Contents/Helpers/storage-scanner-worker'
        self.helper.parent.mkdir(parents=True)
        self.helper.write_bytes(b'previous signed scanner bytes')
        (self.donor / 'Contents/Resources').mkdir()
        (self.donor / 'Contents/Info.plist').write_bytes(plistlib.dumps(dict(
            CFBundleIdentifier=preview.IDENTIFIER, MacExplorerDistributionChannel=preview.CHANNEL,
            MacExplorerReviewCase=self.profile, MacExplorerScannerProvenance=preview.SCANNER_FORMAT,
            CFBundleShortVersionString='0.1.4', CFBundleVersion='63')))
        def signed_parent(argv):
            display = b'Identifier=local.macexplorer.preview\nTeamIdentifier=CDLNJRG82U\nAuthority=Apple Development: Mock\n'
            return subprocess.CompletedProcess(argv, 0, b'', display if '-d' in argv else b'')
        self.command_patch = mock.patch.object(preview, 'command', side_effect=signed_parent)
        self.command_patch.start(); self.addCleanup(self.command_patch.stop)
        actual_digest = preview.d.digest
        self.digest_calls = []
        def digest(path):
            self.digest_calls.append(str(path))
            return 'codesign-tool-sha' if str(path) == '/usr/bin/codesign' else actual_digest(path)
        self.digest_patch = mock.patch.object(preview.d, 'digest', side_effect=digest)
        self.digest_patch.start(); self.addCleanup(self.digest_patch.stop)
        self.signature_patch = mock.patch.object(preview.scanner, 'signed_facts', return_value={})
        self.signature_patch.start(); self.addCleanup(self.signature_patch.stop)
        self.signing = preview.scanner_signing_input(self.signer, self.team)

    def finish_fixture(self):
        result = self._outcome.result
        failures = list(result.failures) + list(result.errors)
        failures += [(case, error) for case, error in getattr(self._outcome, 'errors', []) if error is not None]
        failed = any(case is self or getattr(case, 'test_case', None) is self for case, _ in failures)
        if failed:
            self.temporary._finalizer.detach()
            print('Retained failed owned fixture: ' + str(self.root), file=sys.stderr)
        else:
            self.temporary.cleanup()

    def write_manifest(self, **changes):
        value = dict(format='preview-scanner-v1', profileCase=self.profile, version='0.1.4', build='63',
                     inputSHA256=preview.scanner_input_digest(self.proof), binarySHA256=self.proof['binary_sha256'],
                     signing=self.signing, helperSHA256=hashlib.sha256(self.helper.read_bytes()).hexdigest())
        value.update(changes)
        (self.donor / 'Contents/Resources' / preview.SCANNER_PROVENANCE).write_text(json.dumps(value))

    def target(self):
        app = self.root / 'New.app'
        helper = app / 'Contents/Helpers/storage-scanner-worker'
        helper.parent.mkdir(parents=True)
        helper.write_bytes(b'ordinary product scanner')
        (app / 'Contents/Resources').mkdir()
        return app, helper

    def test_first_adoption_signs_and_seals_provenance(self):
        app, helper = self.target()
        with mock.patch.object(preview, 'command', return_value=subprocess.CompletedProcess([], 0)) as sign:
            self.assertFalse(preview.seal_scanner(app, self.signer, self.team, self.proof, None,
                                                   self.profile, '0.1.4', '64'))
        self.assertEqual(sign.call_count, 1)
        self.assertEqual(sign.call_args.args[0][0:2], ['/usr/bin/codesign', '--force'])
        record = json.loads((app / 'Contents/Resources' / preview.SCANNER_PROVENANCE).read_bytes())
        self.assertEqual(record['helperSHA256'], hashlib.sha256(helper.read_bytes()).hexdigest())
        self.assertEqual(record['binarySHA256'], self.proof['binary_sha256'])

    def test_matching_donor_preserves_exact_signed_bytes(self):
        self.write_manifest()
        selected = preview.scanner_donor(self.donor, self.proof, self.profile, self.signing)
        self.assertEqual(selected, (self.helper, hashlib.sha256(self.helper.read_bytes()).hexdigest()))
        app, helper = self.target()
        with mock.patch.object(preview, 'command', side_effect=AssertionError('must not re-sign donor')):
            self.assertTrue(preview.seal_scanner(app, self.signer, self.team, self.proof, selected,
                                                  self.profile, '0.1.4', '64'))
        self.assertEqual(helper.read_bytes(), self.helper.read_bytes())

    def test_changed_inputs_refuse_donation_and_tampering_stops(self):
        self.write_manifest()
        changed = dict(self.proof, binary_sha256='changed')
        self.assertIsNone(preview.scanner_donor(self.donor, changed, self.profile, self.signing))
        changed_signer = dict(self.signing, identity='0' * 40)
        self.assertIsNone(preview.scanner_donor(self.donor, self.proof, self.profile, changed_signer))
        self.helper.write_bytes(b'tampered scanner')
        with self.assertRaisesRegex(RuntimeError, 'changed after provenance'):
            preview.scanner_donor(self.donor, self.proof, self.profile, self.signing)

    def test_donor_checks_parent_seal_and_exact_info_each_time(self):
        self.write_manifest()
        with mock.patch.object(preview, 'command', side_effect=subprocess.CalledProcessError(1, 'codesign')):
            with self.assertRaises(subprocess.CalledProcessError):
                preview.scanner_donor(self.donor, self.proof, self.profile, self.signing)
        with mock.patch.object(preview, 'command', return_value=subprocess.CompletedProcess(
                [], 0, b'', b'Identifier=local.macexplorer.preview\nTeamIdentifier=not set\nSignature=adhoc\n')):
            with self.assertRaisesRegex(RuntimeError, 'parent signing identity'):
                preview.scanner_donor(self.donor, self.proof, self.profile, self.signing)
        info_path = self.donor / 'Contents/Info.plist'
        info = plistlib.loads(info_path.read_bytes())
        info['MacExplorerDistributionChannel'] = 'other'
        info_path.write_bytes(plistlib.dumps(info))
        with self.assertRaisesRegex(RuntimeError, 'exact Preview profile'):
            preview.scanner_donor(self.donor, self.proof, self.profile, self.signing)
        info['MacExplorerDistributionChannel'] = preview.CHANNEL
        info['MacExplorerScannerProvenance'] = 'other'
        info_path.write_bytes(plistlib.dumps(info))
        with self.assertRaisesRegex(RuntimeError, 'marker changed'):
            preview.scanner_donor(self.donor, self.proof, self.profile, self.signing)

    def test_missing_donor_receipt_fresh_sign_path_requires_no_marker(self):
        info_path = self.donor / 'Contents/Info.plist'
        info = plistlib.loads(info_path.read_bytes())
        del info[preview.SCANNER_INFO_KEY]
        info_path.write_bytes(plistlib.dumps(info))
        self.assertIsNone(preview.scanner_donor(self.donor, self.proof, self.profile, self.signing))
        info[preview.SCANNER_INFO_KEY] = preview.SCANNER_FORMAT
        info_path.write_bytes(plistlib.dumps(info))
        with self.assertRaisesRegex(RuntimeError, 'marker has no provenance'):
            preview.scanner_donor(self.donor, self.proof, self.profile, self.signing)

    def test_redirected_donor_refused_before_file_body_read(self):
        self.write_manifest()
        private = self.root / 'private-data'; private.write_bytes(b'never read this')
        self.helper.unlink(); self.helper.symlink_to(private)
        with self.assertRaisesRegex(ValueError, 'redirected'):
            preview.scanner_donor(self.donor, self.proof, self.profile, self.signing)
        self.assertNotIn(str(private), self.digest_calls)

    def test_native_package_requires_current_scanner_provenance_before_allocation(self):
        info = self.root / 'xcode-release/Build/Products/Release/Mac Explorer.app/Contents/Info.plist'
        info.parent.mkdir(parents=True)
        info.write_bytes(plistlib.dumps({'CFBundleIdentifier': 'local.macexplorer.development'}))
        with mock.patch.object(preview, 'checked_case', return_value=self.root), \
                mock.patch.object(preview, 'inventory', return_value={}), \
                mock.patch.object(preview.d, 'native_sources', return_value={}), \
                mock.patch.object(preview.scanner, 'embedded_provenance', return_value=None), \
                mock.patch.object(dev, 'BUILD', self.root), \
                mock.patch.object(dev, 'local_directory', side_effect=AssertionError('artifact allocated')) as allocate, \
                mock.patch.object(preview, 'seal_bundle', side_effect=AssertionError('signed')) as sign:
            with self.assertRaisesRegex(RuntimeError, 'Current scanner provenance required'):
                preview.package_native('Release', '0.1.4', '64', self.profile, repository_profile=True)
        allocate.assert_not_called()
        sign.assert_not_called()

    def test_missing_release_symbols_stop_before_preview_allocation(self):
        app = self.root / 'xcode-release/Build/Products/Release/Mac Explorer.app'
        executable = app / 'Contents/MacOS/Mac Explorer'
        executable.parent.mkdir(parents=True)
        executable.write_bytes(b'generated executable')
        (app / 'Contents/Info.plist').write_bytes(plistlib.dumps({'CFBundleIdentifier': 'local.macexplorer.development'}))
        with mock.patch.object(preview, 'checked_case', return_value=self.root), \
                mock.patch.object(preview.d, 'native_sources', return_value={'README.md': 'generated'}), \
                mock.patch.object(preview.scanner, 'embedded_provenance', return_value=self.proof), \
                mock.patch.object(dev, 'BUILD', self.root), \
                mock.patch.object(dev, 'local_directory', side_effect=AssertionError('artifact allocated')) as allocate, \
                mock.patch.object(preview, 'seal_bundle', side_effect=AssertionError('signed')) as sign:
            with self.assertRaisesRegex(RuntimeError, 'requires its matching main-app symbols'):
                preview.package_native('Release', '0.1.4', '64', self.profile, repository_profile=True)
        allocate.assert_not_called()
        sign.assert_not_called()

    def test_main_symbol_size_limit_is_separate_from_helpers_and_preview_apps(self):
        bundle = self.root / 'Mac Explorer.app.dSYM'
        dwarf = bundle / 'Contents/Resources/DWARF/Mac Explorer'
        dwarf.parent.mkdir(parents=True)
        binary = self.root / 'Mac Explorer'
        helper = self.root / 'storage-scanner-worker'
        binary.touch(); helper.touch()
        size = preview.MAX_PREVIEW_BUNDLE_BYTES + 1
        with dwarf.open('xb') as data:
            data.truncate(size)
        identifiers = {'arm64': '722790C5-CEBE-4BD4-9DDA-BF35A69C01D1'}
        dwarf_info = subprocess.CompletedProcess([], 0, 'DW_TAG_compile_unit', '')
        with mock.patch.object(helper_symbols, 'uuids', return_value=identifiers), \
                mock.patch.object(helper_symbols.subprocess, 'run', return_value=dwarf_info):
            self.assertEqual(helper_symbols.validate(binary, bundle)['UUIDs'], identifiers)
            with self.assertRaisesRegex(ValueError, 'Debug-symbol bundle exceeds bound'):
                helper_symbols.validate(helper, bundle)
            with mock.patch.object(preview.d, 'digest', return_value='generated') as digest:
                with self.assertRaisesRegex(RuntimeError, 'Local review artifact bound'):
                    preview.inventory(bundle)
                digest.assert_not_called()
                files = preview.main_symbol_inventory(bundle)
                self.assertEqual(files[str(dwarf.relative_to(bundle))]['bytes'], size)
            with dwarf.open('r+b') as data:
                data.truncate(helper_symbols.MAX_MAIN_APP_SYMBOL_BYTES + 1)
            with self.assertRaisesRegex(ValueError, 'Debug-symbol bundle exceeds bound'):
                helper_symbols.validate(binary, bundle)
            with self.assertRaisesRegex(RuntimeError, 'Local review artifact bound'):
                preview.main_symbol_inventory(bundle)

    def test_cloud_pilot_bundles_are_refused_before_preview_copy_or_signing(self):
        app = self.root / 'xcode-release/Build/Products/Release/Mac Explorer.app'
        info = app / 'Contents/Info.plist'
        info.parent.mkdir(parents=True)
        pilots = {
            'TraverseGoogleDriveAccountPilot': {'ClientID': 'generated', 'ClientSecret': 'generated'},
            'TraverseGoogleDriveInstalledClientPilotID': '000-generated.apps.googleusercontent.com',
            'TraverseGoogleDocsInsertionPilot': True,
            'TraverseGoogleDocsReplacementPilot': False,
            'TraverseDropboxAppFolderPilot': 'generatedappkey',
            'TraverseDropboxPersonalPilotAppKey': 'generatedpersonalkey',
            'TraverseOneDrivePersonalPilotClientID': '722790c5-cebe-4bd4-9dda-bf35a69c01d1',
            'TraverseGoogleDrivePreviewClientID': '000-generated.apps.googleusercontent.com',
            'TraverseOneDrivePreviewClientID': '722790c5-cebe-4bd4-9dda-bf35a69c01d1',
        }
        with mock.patch.object(preview, 'checked_case', return_value=self.root), \
                mock.patch.object(dev, 'BUILD', self.root), \
                mock.patch.object(dev, 'local_directory', side_effect=AssertionError('artifact allocated')) as allocate:
            for key, value in pilots.items():
                with self.subTest(key=key):
                    original = plistlib.dumps({'CFBundleIdentifier': 'local.macexplorer.development', key: value})
                    info.write_bytes(original)
                    preview.command.reset_mock()
                    with self.assertRaisesRegex(RuntimeError, 'Cloud pilot configuration'):
                        preview.seal_bundle(app, self.profile, 'ordinary-release', '0.1.4', '64',
                                            self.signer, self.team, 'repository-v1')
                    preview.command.assert_not_called()
                    with self.assertRaisesRegex(RuntimeError, 'Cloud pilot configuration'):
                        preview.package_native('Release', '0.1.4', '64', self.profile, repository_profile=True)
                    preview.command.assert_called_once_with(['codesign', '--verify', '--strict', '--deep', str(app)])
                    self.assertEqual(info.read_bytes(), original)
        allocate.assert_not_called()

    def test_preview_google_callback_requires_the_exact_native_registration(self):
        identifier = '000-generated.apps.googleusercontent.com'
        callback = [dict(CFBundleURLName='local.macexplorer.preview.google-drive',
                         CFBundleURLSchemes=['com.googleusercontent.apps.000-generated'])]
        ordinary = dict(CFBundleDocumentTypes=preview.FOLDER_DOCUMENT_TYPES,
                        MacExplorerPreviewFolderOpening='public-folder-v1')
        authorized = {**ordinary, preview.PREVIEW_GOOGLE_CLIENT_KEY: identifier, 'CFBundleURLTypes': callback}
        self.assertEqual(preview.google_preview_url_types(identifier), callback)
        self.assertTrue(preview.preview_associations_valid(ordinary, folder_opening=True))
        self.assertTrue(preview.preview_associations_valid(authorized, folder_opening=True))
        self.assertFalse(preview.preview_associations_valid({**ordinary, 'CFBundleURLTypes': callback}, folder_opening=True))
        self.assertFalse(preview.preview_associations_valid({**authorized, 'CFBundleURLTypes': callback * 2}, folder_opening=True))
        self.assertFalse(preview.preview_associations_valid({**authorized, preview.PREVIEW_GOOGLE_CLIENT_KEY: 'invalid'},
                                                           folder_opening=True))
        with self.assertRaisesRegex(ValueError, 'ordinary Release'):
            preview.package_native('Debug', '0.1.4', '64', self.profile, repository_profile=True,
                                   google_client_id=identifier)

    def test_new_repository_profile_preserves_existing_review_cases(self):
        with mock.patch.object(preview.d, 'ROOT', self.root), \
                mock.patch.object(preview.d, 'reserve', side_effect=AssertionError('historical test packet used')):
            first = preview.reserve_repository_profile()
            second = preview.reserve_repository_profile()
            self.assertNotEqual(first, second)
            first_root = preview.checked_case(first, 'ordinary-release-review')
            second_root = preview.checked_case(second, 'ordinary-release-review')
            for profile in (first_root, second_root):
                self.assertEqual(set(path.name for path in profile.iterdir()), {'state', 'cache', 'reservation.json'})
                self.assertEqual(profile.stat().st_mode & 0o777, 0o700)
            with self.assertRaisesRegex(RuntimeError, 'Wrong review reservation'):
                preview.checked_case(second, 'motion-audit')

    def test_preview_onedrive_callback_and_both_providers_remain_exact(self):
        microsoft = '722790c5-cebe-4bd4-9dda-bf35a69c01d1'
        callback = [dict(CFBundleURLName='local.macexplorer.preview.onedrive',
                         CFBundleURLSchemes=['msauth.local.macexplorer.preview'])]
        ordinary = dict(CFBundleDocumentTypes=preview.FOLDER_DOCUMENT_TYPES,
                        MacExplorerPreviewFolderOpening='public-folder-v1')
        one = {**ordinary, preview.PREVIEW_ONEDRIVE_CLIENT_KEY: microsoft, 'CFBundleURLTypes': callback}
        self.assertEqual(preview.onedrive_preview_url_types(microsoft), callback)
        self.assertTrue(preview.preview_associations_valid(one, folder_opening=True))
        google = '000-generated.apps.googleusercontent.com'
        both = {**one, preview.PREVIEW_GOOGLE_CLIENT_KEY: google,
                'CFBundleURLTypes': preview.google_preview_url_types(google) + callback}
        self.assertTrue(preview.preview_associations_valid(both, folder_opening=True))
        self.assertFalse(preview.preview_associations_valid({**both, 'CFBundleURLTypes': callback}, folder_opening=True))
        self.assertFalse(preview.preview_associations_valid({**one, preview.PREVIEW_ONEDRIVE_CLIENT_KEY: '0' * 36},
                                                           folder_opening=True))

    def test_exclusive_refresh_keeps_the_exact_previous_bundle(self):
        stage, final, backup = 'Stage.app', 'Preview.app', 'Backup.app'
        for name, data in [(stage, b'new bundle'), (final, b'old bundle')]:
            bundle = self.root / name
            bundle.mkdir()
            (bundle / 'Marker').write_bytes(data)
        old = preview.inventory(self.root / final)
        new = preview.inventory(self.root / stage)
        (self.root / backup).symlink_to(self.root / final, target_is_directory=True)
        with self.assertRaises(OSError) as refused:
            upgrade_preview.retain_and_publish(self.root, stage, final, backup, old, new)
        self.assertEqual(refused.exception.errno, errno.EEXIST)
        self.assertTrue((self.root / backup).is_symlink())
        self.assertEqual(preview.inventory(self.root / final), old)
        self.assertEqual(preview.inventory(self.root / stage), new)
        (self.root / backup).unlink()
        self.assertEqual(upgrade_preview.inspect(self.root, stage, final, backup, old, new), 'prepared')
        upgrade_preview.retain_and_publish(self.root, stage, final, backup, old, new)
        self.assertEqual(upgrade_preview.inspect(self.root, stage, final, backup, old, new), 'published')

    def test_publication_primitives_refuse_changed_paths(self):
        alias = self.root / 'Alias'
        alias.symlink_to(self.root / 'Installed.app', target_is_directory=True)
        with self.assertRaisesRegex(RuntimeError, 'Redirected install parent'):
            install_preview.pinned_parent(alias)
        fd, _ = install_preview.pinned_parent(self.root)
        try:
            for leaf in ['', '.', '..', 'Outside/App', 'nul\0tail']:
                with self.assertRaisesRegex(RuntimeError, 'Invalid publication leaf'):
                    install_preview.publish_exclusive(fd, leaf, 'New.app')
        finally:
            os.close(fd)
        with self.assertRaisesRegex(RuntimeError, 'changed before synchronization'):
            install_preview.flush_stage(self.donor, {'Contents': dict(bytes=0, sha256='generated')})


if __name__ == '__main__': unittest.main(verbosity=2, failfast=True)
