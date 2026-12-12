#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""Emit the Andarium device target as a plist for Xcode 26 in a CI checkout."""

import json
import plistlib
import re
from pathlib import Path, PurePosixPath

PROJECT = Path(__file__).resolve().parents[1] / "Andarium.xcodeproj"


def read_project(path: Path) -> dict:
    # xcprojformatter emits trailing commas. Leave strings (including scripts) intact.
    text = re.sub(r'"(?:[^"\\]|\\.)*"|,(?=\s*[}\]])',
                  lambda m: "" if m[0] == "," else m[0], path.read_text(encoding="utf-8"))
    return json.loads(text)


def device_project(project: dict) -> dict:
    target = next(t for t in project["targets"] if t["name"] == "Andarium")
    objects = {}

    def add(isa, **fields):
        key = f"{len(objects) + 1:024X}"
        objects[key] = dict(isa=isa, **fields)
        return key

    children = []

    def reference(path, kind):
        key = add("PBXFileReference", path=path, sourceTree="SOURCE_ROOT",
                  name=Path(path).name, lastKnownFileType=kind)
        children.append(key)
        return key

    config_files = {config["file"]: None for config in project["configurations"]}
    for path in config_files:
        config_files[path] = reference(path, "text.xcconfig")

    def configurations(settings, base=False):
        configs = []
        for config in project["configurations"]:
            fields = {}
            if base:
                fields["baseConfigurationReference"] = config_files[config["file"]]
            configs.append(add("XCBuildConfiguration", name=config["name"], buildSettings=settings, **fields))
        return add("XCConfigurationList", buildConfigurations=configs,
                   defaultConfigurationIsVisible="0", defaultConfigurationName=project["default-configuration"])

    folders, resources, embedded = [], [], []
    for node in project["files"]:
        if node.get("kind") == "folder" and "Andarium" in node["target-membership"]:
            folder = add("PBXFileSystemSynchronizedRootGroup", path=node["path"], sourceTree="<group>")
            children.append(folder)
            folders.append(folder)
            continue
        for item in node.get("children", [node]):
            for member in item.get("target-membership", []):
                path = str(PurePosixPath(node.get("path", "")) / item["path"]) if item is not node else item["path"]
                if member == "Andarium/resources":
                    kind = {".xcstrings": "text.json.xcstrings", ".xcprivacy": "text.xml", "": "folder"}
                    ref = reference(path, kind[Path(path).suffix])
                    resources.append(add("PBXBuildFile", fileRef=ref))
                elif isinstance(member, dict) and member["build-phase"] == "Andarium/copy/Embed Frameworks":
                    ref = reference(path, "wrapper.xcframework")
                    attrs = []
                    if member.get("code-sign-on-copy"):
                        attrs.append("CodeSignOnCopy")
                    if member.get("header-preservation") == "remove-on-copy":
                        attrs.append("RemoveHeadersOnCopy")
                    embedded.append(add("PBXBuildFile", fileRef=ref, settings={"ATTRIBUTES": attrs}))

    packages = [add("XCLocalSwiftPackageReference", relativePath=p["path"]) for p in project["packages"]]
    products = [add("XCSwiftPackageProductDependency", productName=p["product-name"])
                for p in target["package-product-members"]]
    phases = []
    for phase in target["build-phases"]:
        if phase == "compile-sources":
            key = add("PBXSourcesBuildPhase", files=[])
        elif phase == "frameworks":
            key = add("PBXFrameworksBuildPhase", files=[add("PBXBuildFile", productRef=p) for p in products])
        elif phase == "resources":
            key = add("PBXResourcesBuildPhase", files=resources)
        elif phase["kind"] == "copy" and phase["bundle-base-path"] == "frameworks-directory":
            key = add("PBXCopyFilesBuildPhase", name=phase["name"], dstPath="", dstSubfolderSpec="10", files=embedded)
        elif phase["kind"] == "script":
            script = phase["script"]
            key = add("PBXShellScriptBuildPhase", name=phase["name"], shellPath=phase["shell"], files=[],
                      shellScript="\n".join(script) if isinstance(script, list) else script,
                      alwaysOutOfDate="1" if phase.get("run-on-every-build") else "0")
        else:
            raise ValueError(f"Unsupported Andarium phase {phase}")
        objects[key].update(buildActionMask="2147483647", runOnlyForDeploymentPostprocessing="0")
        phases.append(key)

    app = add("PBXFileReference", path=Path(target["product"]).name, sourceTree="BUILT_PRODUCTS_DIR",
              explicitFileType="wrapper.application", includeInIndex="0")
    product_group = add("PBXGroup", name="Products", sourceTree="<group>", children=[app])
    children.append(product_group)
    # The shared scheme identifies the application by its original target ID.
    objects[target["id"]] = dict(
        isa="PBXNativeTarget", name=target["name"], productName=target["name"], productReference=app,
        productType="com.apple.product-type.application", buildPhases=phases,
        buildConfigurationList=configurations(target["build-settings"]),
        packageProductDependencies=products, fileSystemSynchronizedGroups=folders, dependencies=[], buildRules=[])
    locales = project["localizations"]
    root = add("PBXProject", buildConfigurationList=configurations(project["build-settings"], base=True),
               mainGroup=add("PBXGroup", sourceTree="<group>", children=children), productRefGroup=product_group,
               developmentRegion=locales["development"], knownRegions=[locales["development"], *locales["supported"]],
               packageReferences=packages, targets=[target["id"]], projectDirPath="", projectRoot="",
               preferredProjectObjectVersion="77")
    return dict(archiveVersion="1", classes={}, objectVersion="77", objects=objects, rootObject=root)


if __name__ == "__main__":
    result = device_project(read_project(PROJECT / "project.xcproj"))
    with (PROJECT / "project.pbxproj").open("xb") as stream:
        plistlib.dump(result, stream)
