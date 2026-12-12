#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""The Xcode 26 device project must carry the canonical settings and checks."""

import plistlib
import runpy
import unittest
import xml.etree.ElementTree as ET
from pathlib import Path

APP = Path(__file__).resolve().parents[3] / "Andarium"
converter = runpy.run_path(str(APP / "scripts/xcode26-project.py"))


class DeviceProjectTests(unittest.TestCase):
    def setUp(self):
        project = converter["PROJECT"]
        source = converter["read_project"](project / "project.xcproj")
        self.source = next(t for t in source["targets"] if t["name"] == "Andarium")
        scheme = ET.parse(project / "xcshareddata/xcschemes/Andarium.xcscheme")
        target = scheme.find(".//BuildActionEntry/BuildableReference").attrib["BlueprintIdentifier"]
        result = plistlib.loads(plistlib.dumps(converter["device_project"](source)))
        self.objects = result["objects"]
        self.assertEqual(self.objects[result["rootObject"]]["targets"], [target])
        self.target = self.objects[target]
        self.phases = [self.objects[k] for k in self.target["buildPhases"]]

    def test_device_settings_and_checks(self):
        configs = self.objects[self.target["buildConfigurationList"]]["buildConfigurations"]
        release = next(self.objects[k] for k in configs if self.objects[k]["name"] == "Release")
        self.assertEqual(release["buildSettings"], self.source["build-settings"])
        scripts = [p for p in self.source["build-phases"] if isinstance(p, dict) and p["kind"] == "script"]
        self.assertEqual([p["shellScript"] for p in self.phases if p["isa"] == "PBXShellScriptBuildPhase"],
                         [s["script"] if isinstance(s["script"], str) else "\n".join(s["script"]) for s in scripts])
        self.assertIn("check-embedded-artifacts.py", self.phases[-1]["shellScript"])

    def test_device_inputs(self):
        self.assertEqual({self.objects[k]["path"] for k in self.target["fileSystemSynchronizedGroups"]},
                         {"Andarium/Shared", "Andarium/Live", "../GuestHost/Sources"})
        self.assertEqual({self.objects[k]["productName"] for k in self.target["packageProductDependencies"]},
                         {"AndariumCore", "GuestHostCore"})

        def paths(isa):
            phase = next(p for p in self.phases if p["isa"] == isa)
            return {self.objects[self.objects[k]["fileRef"]]["path"] for k in phase["files"]}

        resources = paths("PBXResourcesBuildPhase")
        self.assertIn("Config/PrivacyInfo.xcprivacy", resources)
        self.assertIn("Localization/Localizable.xcstrings", resources)
        self.assertIn("../.build/andarium-system", resources)
        self.assertEqual({Path(path).stem for path in paths("PBXCopyFilesBuildPhase")},
                         {"KRuntime_Android_6_18_4K", "MesaEGL", "MesaGallium"})


if __name__ == "__main__":
    unittest.main()
