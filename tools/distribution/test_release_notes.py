import copy
from datetime import date, timedelta
import json
import unittest
from private_feed import notes as feed_notes
import release_notes as notes

class ReleaseHistoryTests(unittest.TestCase):
    def setUp(self):self.catalog=notes.read()
    def rejects(self,value):
        with self.assertRaises((ValueError,TypeError,KeyError)):notes.decode(json.dumps(value).encode())
    def test_first_public_version_preserves_prior_beta_history(self):
        notes.verify_bundled()
        first_public = notes.release_for_build(self.catalog, '0.1.0', 93)
        self.assertEqual(first_public['state'], 'published')
        self.assertTrue(notes.eligible_for_update(first_public))
        prior_preview = notes.release_for_build(self.catalog, '0.1.6', 91)
        self.assertEqual(prior_preview['state'], 'preview')
        published = notes.release_for_build(self.catalog, '0.1.4', '69')
        self.assertEqual(published['build'], 69)
        self.assertEqual(published['state'], 'published')
        self.assertEqual(published['era'], 'beforePublicLaunch')
        self.assertFalse(notes.eligible_for_update(published))
    def test_duplicate_or_reordered_build_refused(self):
        newest=self.catalog['releases'][0]
        for key,value in [('build',newest['build']),('build',newest['build']+1)]:
            case=copy.deepcopy(self.catalog);case['releases'][1][key]=value;self.rejects(case)
    def test_repeated_display_versions_keep_distinct_machine_builds(self):
        case=copy.deepcopy(self.catalog)
        case['releases'][1]['version']=case['releases'][0]['version']
        decoded=notes.decode(json.dumps(case).encode())
        for entry in decoded['releases'][:2]:
            self.assertIs(notes.release_for_build(decoded, entry['version'], entry['build']), entry)
        self.assertIsNone(notes.release_for_build(decoded, '0.1.0', '999999'))
        for build in [True, '092', '', -1]:
            with self.assertRaises(ValueError):notes.release_for_build(decoded, '0.1.0', build)
    def test_wrong_date_and_date_reversal_refused(self):
        newest = date.fromisoformat(self.catalog['releases'][0]['date'])
        future = (newest + timedelta(days=1)).isoformat()
        for value in ['2026-02-30', '2026-1-2', future]:
            case = copy.deepcopy(self.catalog)
            case['releases'][1]['date'] = value
            self.rejects(case)
    def test_unknown_states_or_private_fields_refused(self):
        case=copy.deepcopy(self.catalog);case['releases'][0]['state']='released';self.rejects(case)
        case=copy.deepcopy(self.catalog);case['releases'][0]['credential']='secret';self.rejects(case)
    def test_unbounded_or_control_text_refused(self):
        for value in ['x'*1001,'bad\x00value','bad\nvalue']:
            case=copy.deepcopy(self.catalog);case['releases'][0]['sections'][0]['changes']=[value];self.rejects(case)
    def test_boolean_build_is_not_a_version(self):
        case=copy.deepcopy(self.catalog);case['releases'][0]['build']=True;self.rejects(case)
    def test_legacy_catalog_still_produces_readable_notes(self):
        entry = {'version': '0.1.0', 'build': 1, 'state': 'preview', 'date': '2026-01-01',
                 'title': 'Legacy preview', 'summary': 'Original flat notes.', 'changes': ['A file browser.']}
        legacy = notes.decode(json.dumps({'schema': 1, 'releases': [entry]}).encode())
        self.assertEqual(notes.sections(entry), [{'title': 'Changes', 'changes': entry['changes']}])
        self.assertIn('<h2>Changes</h2>', feed_notes(entry).decode())
        self.assertIn('title: "Changes"', notes.swift(legacy))
    def test_ordered_sections_are_shared_with_escaped_feed_notes(self):
        entry = self.catalog['releases'][0]
        entry['sections'] = [{'title': 'A & B', 'changes': ['<one>']},
                             {'title': 'Fixes', 'changes': ['Second group']}]
        parsed = notes.decode(json.dumps(self.catalog).encode())
        html = feed_notes(parsed['releases'][0]).decode()
        self.assertIn('<h2>A &amp; B</h2><ul><li>&lt;one&gt;</li>', html)
        self.assertLess(html.index('A &amp; B'), html.index('Fixes'))
        swift = notes.swift(parsed)
        self.assertLess(swift.index('title: "A & B"'), swift.index('title: "Fixes"'))
    def test_invalid_section_shapes_fail_closed(self):
        for sections in [[], [{'title': 'A', 'changes': ['x']}, {'title': 'a', 'changes': ['y']}],
                         [{'title': 'A', 'changes': ['x'] * 13}, {'title': 'B', 'changes': ['x'] * 12}]]:
            case = copy.deepcopy(self.catalog)
            case['releases'][0]['sections'] = sections
            self.rejects(case)

if __name__=='__main__':unittest.main()
