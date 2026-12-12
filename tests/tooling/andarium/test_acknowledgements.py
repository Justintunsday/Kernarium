#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Andarium acknowledges every framework and prefix library it embeds.

The Acknowledgements resource must name a project, its copyright holders and
its license, with the license text, for each framework the Andarium project
embeds and each component of the iOS device prefixes' contracts. The checks run
on the checked-in resource and on copies with one acknowledgement removed, so a
framework or library added without one fails here.
"""

from __future__ import annotations

__import__("sys").dont_write_bytecode = True

import copy
import hashlib
import importlib.util
import json
import pathlib
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

REPOSITORY = pathlib.Path(__file__).resolve().parents[3]
SCRIPT = REPOSITORY / "Andarium" / "scripts" / "acknowledgements.py"
sys.path.insert(0, str(SCRIPT.parent))
import acknowledgements as ack  # noqa: E402

NOT_ACKNOWLEDGED = ("Andarium", "System", "User-Mode Linux")

# The paragraph the owner approved for the page of Android Open Source Project
# (British spelling as approved), and the title of the row that opens the
# notices. The application's code and catalog carry them word for word.
APPROVED_PARAGRAPH = (
    "Andarium contains machine code translated from the libraries of the Android system it runs, "
    "so that those libraries start and run faster. The translated code is derived from the original "
    "libraries and stays under their licences: Apache License 2.0 for the Android Open Source Project "
    "and LineageOS, and the BSD, MIT, zlib and other licences of the libraries they include. Every "
    "notice that applies to a translated library is listed under Translated system libraries."
)
ROW_TITLE = "Translated system libraries"
SWIFT = REPOSITORY / "Andarium/Andarium/Shared/Acknowledgements.swift"
MAGISK = REPOSITORY / "android/lineage-24/metadata/magisk.env"
CATALOG = REPOSITORY / "Andarium/Localization/Localizable.xcstrings"


class AcknowledgementsTests(unittest.TestCase):
    def setUp(self) -> None:
        self.document = json.loads(ack.RESOURCE.read_text(encoding="utf-8"))
        self.frameworks = ack.embedded_frameworks()
        self.components = ack.device_components()

    def problems(self, document: dict) -> list[str]:
        return ack.check_document(document, self.frameworks, self.components)

    def test_the_resource_covers_what_the_app_embeds(self) -> None:
        self.assertEqual(self.problems(self.document), [])

    def test_the_inputs_are_not_empty(self) -> None:
        # A checker that finds nothing to check proves nothing.
        self.assertGreaterEqual(len(self.frameworks), 5)
        self.assertGreaterEqual(len(self.components), 10)
        self.assertIn("KRuntime_Android_6_18_4K", self.frameworks)
        self.assertIn("mesa", self.components)
        self.assertIn("libslirp", self.components)

    def test_an_unacknowledged_framework_fails(self) -> None:
        for framework in sorted(self.frameworks):
            with self.subTest(framework=framework):
                document = copy.deepcopy(self.document)
                for project in document["projects"]:
                    project["frameworks"] = [name for name in project["frameworks"] if name != framework]
                found = self.problems(document)
                self.assertTrue(
                    any(f"framework {framework} has no acknowledgement" in line for line in found), found
                )

    def test_an_unacknowledged_library_fails(self) -> None:
        for component in sorted(self.components):
            with self.subTest(component=component):
                document = copy.deepcopy(self.document)
                for project in document["projects"]:
                    project["components"] = [name for name in project["components"] if name != component]
                found = self.problems(document)
                self.assertTrue(
                    any(f"library {component} has no acknowledgement" in line for line in found), found
                )

    def test_a_new_framework_or_library_fails(self) -> None:
        found = ack.check_document(self.document, self.frameworks | {"NewFramework"}, self.components | {"newlib"})
        self.assertTrue(any("NewFramework" in line for line in found), found)
        self.assertTrue(any("newlib" in line for line in found), found)

    def test_a_stale_entry_fails(self) -> None:
        found = ack.check_document(self.document, self.frameworks - {"MesaEGL"}, self.components - {"libslirp"})
        self.assertTrue(any("MesaEGL is not embedded" in line for line in found), found)
        self.assertTrue(any("libslirp is in no iOS device prefix" in line for line in found), found)

    def test_a_project_needs_its_fields_and_text(self) -> None:
        for field in ("name", "copyright", "license", "spdx"):
            with self.subTest(field=field):
                document = copy.deepcopy(self.document)
                document["projects"][-1][field] = " "
                self.assertTrue(any(f"no {field}" in line for line in self.problems(document)))
        document = copy.deepcopy(self.document)
        document["projects"][-1]["texts"] = []
        document["projects"][-1]["licenses"] = []
        self.assertTrue(any("no license text" in line for line in self.problems(document)))
        document = copy.deepcopy(self.document)
        document["licenses"]["apache-2.0"]["text"] = ""
        self.assertTrue(any("'apache-2.0' is missing" in line for line in self.problems(document)))

    def test_every_project_names_a_group_and_an_id_once(self) -> None:
        identifiers = [project["id"] for project in self.document["projects"]]
        self.assertEqual(len(identifiers), len(set(identifiers)))
        groups = {group["id"] for group in self.document["groups"]}
        self.assertTrue(all(project["group"] in groups for project in self.document["projects"]))

    def test_the_overlapping_and_unshipped_names_are_gone(self) -> None:
        names = {project["name"] for project in self.document["projects"]}
        self.assertEqual(names & set(NOT_ACKNOWLEDGED), set())
        for expected in ("Android Open Source Project", "LineageOS", "Linux", "Mesa", "virglrenderer"):
            self.assertIn(expected, names)

    def test_the_command_line_check_passes(self) -> None:
        result = subprocess.run(
            [sys.executable, "-B", str(SCRIPT), "--coverage"],
            check=False,
            stdin=subprocess.DEVNULL,
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(result.returncode, 0, result.stderr)


class TranslatedLibrariesTests(unittest.TestCase):
    """The notices of the translated libraries are the artifact's, the paragraph is the owner's."""

    def setUp(self) -> None:
        self.document = json.loads(ack.RESOURCE.read_text(encoding="utf-8"))
        self.project = next(p for p in self.document["projects"] if p["id"] == ack.TRANSLATED_ID)

    def test_the_resource_lists_the_notices_under_android(self) -> None:
        self.assertEqual(self.project["parent"], "android")
        self.assertEqual(self.project["requires_framework"], ack.AOT_FRAMEWORK)
        self.assertEqual(self.project["name"], ROW_TITLE)
        self.assertEqual(len(self.project["texts"]), 44)
        titles = [notice["title"] for notice in self.project["texts"]]
        self.assertTrue(all(title.strip() for title in titles))
        self.assertEqual(titles, sorted(titles, key=str.lower))
        android = next(p for p in self.document["projects"] if p["id"] == "android")
        self.assertIn(ack.AOT_FRAMEWORK, android["frameworks"])

    def test_a_parent_or_framework_that_is_not_there_fails(self) -> None:
        frameworks = ack.embedded_frameworks()
        components = ack.device_components()
        document = copy.deepcopy(self.document)
        next(p for p in document["projects"] if p["id"] == ack.TRANSLATED_ID)["parent"] = "nothing"
        self.assertTrue(any("parent 'nothing' is not a project" in line
                            for line in ack.check_document(document, frameworks, components)))
        self.assertTrue(any("requires framework UmlArm64Aot that the application does not embed" in line
                            for line in ack.check_document(self.document, frameworks - {ack.AOT_FRAMEWORK}, components)))
        document = copy.deepcopy(self.document)
        for project in document["projects"]:
            project["frameworks"] = [name for name in project["frameworks"] if name != ack.AOT_FRAMEWORK]
        self.assertTrue(any("requires framework UmlArm64Aot that no project acknowledges" in line
                            for line in ack.check_document(document, frameworks, components)))

    def artifact(self, libraries: list) -> pathlib.Path:
        directory = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        (directory / "licences.json").write_text(
            json.dumps({"release_id": "x", "libraries": libraries}), encoding="utf-8")
        return directory

    def test_each_distinct_notice_is_listed_once_in_a_fixed_order(self) -> None:
        apache = "\n   Apache License\n   Version 2.0\n\n   The terms of the license apply to every file.\n"
        padded = apache.replace("\n\n", "\n  \n")
        libraries = [
            {"path": "/system/lib64/a.so", "labels": [], "notices": [
                {"id": "b2", "text": "Permission is hereby granted, free of charge.\n"},
                {"id": "a1", "text": padded}]},
            {"path": "/system/lib64/b.so", "labels": [], "notices": [
                {"id": "a1", "text": apache}, {"id": "c3", "text": "=====\nZ notice\n"}]},
        ]
        with mock.patch.object(ack.release_artifact, "verify", return_value={}):
            notices, _ = ack.translated_notices(self.artifact(libraries))
        self.assertEqual([n["title"] for n in notices],
                         ["Apache License", "Permission is hereby granted, free of charge.", "Z notice"])
        self.assertEqual(notices[0]["text"].split(), apache.split())
        # The same notice under one identifier with texts that differ in white space: one entry.
        with mock.patch.object(ack.release_artifact, "verify", return_value={}):
            self.assertEqual(ack.translated_notices(self.artifact(list(reversed(libraries))))[0], notices)

    def test_an_artifact_that_is_not_one_or_has_no_notice_is_refused(self) -> None:
        empty = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        with self.assertRaises(ack.Problem) as raised:
            ack.translated_notices(empty)
        self.assertIn("is not an AOT artifact", str(raised.exception))
        with mock.patch.object(ack.release_artifact, "verify", return_value={}):
            with self.assertRaises(ack.Problem):
                ack.translated_notices(self.artifact([{"path": "/p", "labels": [], "notices": []}]))

    def test_licences_that_do_not_list_notices_are_refused(self) -> None:
        for licences in ({}, {"libraries": None}, {"libraries": [{"path": "/p"}]},
                         {"libraries": [{"notices": [{"id": "a"}]}]}, {"libraries": []}):
            with self.subTest(licences=licences), self.assertRaises(ack.Problem):
                ack.notices_of(licences)

    def test_the_entry_the_archive_check_derives_is_the_one_the_resource_carries(self) -> None:
        # scripts/check-embedded-artifacts.py renders the entry it expects with
        # this function; the resource is written with it.
        self.assertEqual(self.project, ack.translated_project(self.project["texts"]))

    def test_without_an_accepted_artifact_one_must_be_named(self) -> None:
        root = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        with self.assertRaises(ack.Problem) as raised:
            ack.aot_artifact_directory(root, None)
        self.assertIn("--aot-artifact", str(raised.exception))
        named = root / "artifact"
        self.assertEqual(ack.aot_artifact_directory(root, named), named)

    def test_the_applications_text_is_the_approved_paragraph_in_four_languages(self) -> None:
        self.assertIn(APPROVED_PARAGRAPH, SWIFT.read_text(encoding="utf-8"))
        self.assertIn(f'"{ROW_TITLE}"', SWIFT.read_text(encoding="utf-8"))
        strings = json.loads(CATALOG.read_text(encoding="utf-8"))["strings"]
        for key in (APPROVED_PARAGRAPH, ROW_TITLE):
            entry = strings[key]
            self.assertEqual(sorted(entry["localizations"]), ["ja", "zh-Hans", "zh-Hant"])
            for language, localization in entry["localizations"].items():
                self.assertEqual(localization["stringUnit"]["state"], "translated", language)
                self.assertTrue(localization["stringUnit"]["value"].strip(), language)


class GeneratedFromTests(unittest.TestCase):
    """The resource records the licence list it was generated from, which the
    archive check compares with the accepted AOT artifact's."""

    def setUp(self) -> None:
        self.document = json.loads(ack.RESOURCE.read_text(encoding="utf-8"))

    def test_the_resource_records_the_digest_of_the_notices_it_was_generated_from(self) -> None:
        digest = self.document[ack.GENERATED_FROM][ack.AOT_LICENCES_KEY]
        self.assertRegex(digest, r"^[0-9a-f]{64}$")

    def test_device_refresh_changes_only_the_translated_entry_and_digest(self) -> None:
        directory = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        resource = directory / ack.RESOURCE.name
        resource.write_bytes(ack.RESOURCE.read_bytes())
        notices = [{"title": "App", "text": "An additional library"}]
        digest = "ab" * 32
        with mock.patch.object(ack, "translated_notices", return_value=(notices, digest)) as read:
            self.assertEqual(ack.main(["--refresh-aot", "--resource", str(resource),
                                       "--aot-artifact", str(directory)]), 0)
            read.assert_called_once_with(directory)
        self.document[ack.GENERATED_FROM][ack.AOT_LICENCES_KEY] = digest
        entry = next(p for p in self.document["projects"] if p["id"] == ack.TRANSLATED_ID)
        entry["texts"] = notices
        self.assertEqual(json.loads(resource.read_text(encoding="utf-8")), self.document)

    def test_a_resource_without_a_well_formed_digest_fails(self) -> None:
        frameworks, components = ack.embedded_frameworks(), ack.device_components()
        for label, change in (
            ("absent", lambda d: d.pop(ack.GENERATED_FROM)),
            ("not an object", lambda d: d.__setitem__(ack.GENERATED_FROM, "x")),
            ("no digest", lambda d: d[ack.GENERATED_FROM].clear()),
            ("short", lambda d: d[ack.GENERATED_FROM].update({ack.AOT_LICENCES_KEY: "ab" * 31})),
            ("upper case", lambda d: d[ack.GENERATED_FROM].update({ack.AOT_LICENCES_KEY: "AB" * 32})),
            ("not text", lambda d: d[ack.GENERATED_FROM].update({ack.AOT_LICENCES_KEY: 7})),
        ):
            with self.subTest(label):
                document = copy.deepcopy(self.document)
                change(document)
                found = ack.check_document(document, frameworks, components)
                self.assertTrue(any(ack.AOT_LICENCES_KEY in line for line in found), found)

    def test_the_digest_is_that_of_the_licences_the_notices_were_read_from(self) -> None:
        directory = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        libraries = [{"path": "/system/lib64/a.so", "labels": [], "notices": [{"id": "a", "text": "Notice A\n"}]}]
        (directory / "licences.json").write_text(
            json.dumps({"release_id": "x", "libraries": libraries}), encoding="utf-8")
        with mock.patch.object(ack.release_artifact, "verify", return_value={}):
            _, digest = ack.translated_notices(directory)
        self.assertEqual(digest, hashlib.sha256((directory / "licences.json").read_bytes()).hexdigest())

    def test_the_generator_writes_the_digest_it_was_given(self) -> None:
        class Texts:
            """Any license file, with the placeholder the MIT template fills."""

            def read(self, source, relative, **options):
                return "Permission is granted.\n\nCopyright (c) <year> <copyright holders>\n"

            def agreeing(self, copies):
                return self.read(*copies[0])

        document = ack.build(Texts(), [{"title": "Notice", "text": "Notice"}], "cd" * 32)  # type: ignore[arg-type]
        self.assertEqual(document[ack.GENERATED_FROM], {ack.AOT_LICENCES_KEY: "cd" * 32})
        self.assertEqual(json.loads(ack.render(document))[ack.GENERATED_FROM], document[ack.GENERATED_FROM])

    def test_the_archive_check_reads_the_keys_the_generator_writes(self) -> None:
        spec = importlib.util.spec_from_file_location(
            "check_embedded_artifacts", REPOSITORY / "scripts/check-embedded-artifacts.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        self.assertEqual(module.ACKNOWLEDGEMENTS_FROM, ack.GENERATED_FROM)
        self.assertEqual(module.ACKNOWLEDGEMENTS_LICENCES, ack.AOT_LICENCES_KEY)
        self.assertEqual(REPOSITORY / module.ACKNOWLEDGEMENTS, ack.RESOURCE)
        self.assertEqual(module.BUNDLED_ACKNOWLEDGEMENTS, ack.RESOURCE.name)
        self.assertEqual(REPOSITORY / module.ACKNOWLEDGEMENTS_GENERATOR, SCRIPT)

    def test_the_magisk_version_the_pages_state_is_the_releases(self) -> None:
        # The one thing of the Android release besides the AOT notices that the
        # generator states: the tag that the source of Magisk is named at.
        text = MAGISK.read_text(encoding="utf-8")
        self.assertIn(f"LINEAGE24_MAGISK_VERSION='{ack.MAGISK_VERSION}'", text)


class RootProjectsTests(unittest.TestCase):
    """Magisk and BusyBox: shown only where the release carries root, each with
    the full text of its license and one statement of where the source is."""

    def setUp(self) -> None:
        self.document = json.loads(ack.RESOURCE.read_text(encoding="utf-8"))
        self.projects = {p["id"]: p for p in self.document["projects"]}

    def test_both_are_in_the_resource_for_root_only(self) -> None:
        for identifier, shared in (("magisk", "gpl-3.0"), ("busybox", "gpl-2.0")):
            with self.subTest(project=identifier):
                project = self.projects[identifier]
                self.assertIs(project["requires_root"], True)
                self.assertEqual(project["group"], "system")
                self.assertEqual(project["licenses"], [shared])
                self.assertTrue(self.document["licenses"][shared]["text"].strip())
        self.assertNotIn("requires_root", self.projects["linux"])

    def test_the_notice_lines_name_the_contributors_and_no_person(self) -> None:
        wanted = {
            "magisk": ("The Magisk contributors", "GNU GPL v3 or later", "GPL-3.0-or-later"),
            "busybox": ("The BusyBox contributors", "GNU GPL v2", "GPL-2.0-only"),
        }
        for identifier, (copyright, label, spdx) in wanted.items():
            with self.subTest(project=identifier):
                project = self.projects[identifier]
                self.assertEqual((project["copyright"], project["license"], project["spdx"]), (copyright, label, spdx))

    def test_each_names_the_magisk_project_and_the_version_as_the_source(self) -> None:
        for identifier in ("magisk", "busybox"):
            with self.subTest(project=identifier):
                notice = next(t for t in self.projects[identifier]["texts"] if t["title"] == "Source code")
                self.assertEqual(notice["text"], ack.MAGISK_SOURCE_NOTICE)
        self.assertIn(ack.MAGISK_SOURCE, ack.MAGISK_SOURCE_NOTICE)
        self.assertEqual(ack.MAGISK_SOURCE, "https://github.com/topjohnwu/Magisk")
        self.assertEqual(ack.MAGISK_SOURCE_NOTICE.count(ack.MAGISK_VERSION), 2)

    def test_requires_root_means_true(self) -> None:
        document = copy.deepcopy(self.document)
        next(p for p in document["projects"] if p["id"] == "magisk")["requires_root"] = False
        found = ack.check_document(document, ack.embedded_frameworks(), ack.device_components())
        self.assertTrue(any("magisk: requires_root is False" in line for line in found), found)

    def test_the_gpl3_text_is_taken_only_from_copies_that_agree(self) -> None:
        root = pathlib.Path(self.enterContext(tempfile.TemporaryDirectory()))
        for name, data in (("one", b"GNU GENERAL PUBLIC LICENSE\r\nVersion 3\r\n"), ("two", b"GNU GENERAL PUBLIC LICENSE\nVersion 3\n"),
                           ("three", b"GNU GENERAL PUBLIC LICENSE\nVersion 3.\n")):
            (root / name).mkdir()
            (root / name / "COPYING").write_bytes(data)
        texts = ack.Texts(root, None)
        # Line endings are normalised away; nothing else is.
        self.assertEqual(texts.agreeing((("one", "COPYING"), ("two", "COPYING"))).split(), ["GNU", "GENERAL", "PUBLIC", "LICENSE", "Version", "3"])
        with self.assertRaises(ack.Problem) as raised:
            texts.agreeing((("one", "COPYING"), ("three", "COPYING")))
        self.assertIn("differ", str(raised.exception))
        self.assertEqual(len(ack.GPL3_COPIES), 2)
        self.assertEqual(len({source for source, _ in ack.GPL3_COPIES}), 2)


class ReflowTests(unittest.TestCase):
    def test_hard_wrapped_paragraphs_join_and_blocks_stay(self) -> None:
        wrapped = (
            "The licenses for most software are designed to take away your freedom to\n"
            "share and change it.  By contrast, the GNU General Public License is\n"
            "intended to guarantee your freedom to share and change free software."
        )
        block = "Juha Pirkola.\nGregory M. Christy.\nThe Regents of the University of California."
        text = f"{wrapped}\n\n{block}"
        result = ack.reflow(text)
        self.assertEqual(result.split("\n\n")[0].count("\n"), 0)
        self.assertEqual(result.split("\n\n")[1], block)
        self.assertEqual(result.split(), text.split())

    def test_a_changed_word_is_refused(self) -> None:
        with self.assertRaises(ack.Problem):
            ack.clean("one two three", original="one two four")


if __name__ == "__main__":
    unittest.main()
