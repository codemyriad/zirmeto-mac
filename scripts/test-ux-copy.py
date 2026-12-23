#!/usr/bin/env python3
"""Offline regressions for shared keys passed indirectly through SettingsGroup."""
import runpy
import unittest
from pathlib import Path

checker = runpy.run_path(str(Path(__file__).with_name('check-ux-copy.py')))


class SettingsGroupCopyTests(unittest.TestCase):
    def test_title_subtitle_and_caption_are_checked_across_lines(self):
        source = '''SettingsGroup(
            "search.title",
            subtitle: "settings.transcription.speech.description",
            caption: "settings.transcription.footnote", headerTrailing: {
                Text(UXText.text("common.done"))
            }) { content }'''
        self.assertCountEqual(checker['shared_keys'](source), [
            'search.title', 'settings.transcription.speech.description',
            'settings.transcription.footnote', 'common.done',
        ])

    def test_nil_subtitle_does_not_hide_caption(self):
        self.assertEqual(checker['shared_keys'](
            'SettingsGroup("search.title", subtitle: nil, caption: "common.search") {}'
        ), ['search.title', 'common.search'])

    def test_gnome_only_key_is_rejected_in_each_group_position(self):
        for source in [
            'SettingsGroup("common.search") {}',
            'SettingsGroup("search.title", subtitle: "common.search") {}',
            'SettingsGroup("search.title", caption: "common.search") {}',
        ]:
            with self.subTest(source=source):
                with self.assertRaises(AssertionError):
                    checker['validate_shared_keys'](Path('fixture.swift'), source)


if __name__ == '__main__':
    unittest.main()
