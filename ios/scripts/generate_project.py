#!/usr/bin/env python3
"""Generates QuicknoteProbe.xcodeproj deterministically from the prototype
source tree, using only the Python standard library.

Everything this script emits is derived from the files present in App/,
Shared/, and ControlExtension/, with local Core and Diagnostics package
products plus the authored Config/Info.plists. Rerunning it after source changes regenerates an
equivalent project; ids are stable hashes of their object labels, so the
output only changes when the inputs change.

Targets:
  QuicknoteProbeApp      com.apple.product-type.application
  QuicknoteProbeControls com.apple.product-type.app-extension (embedded)
"""

from __future__ import annotations

import hashlib
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
PROJECT_NAME = "QuicknoteProbe"

APP_TARGET = "QuicknoteProbeApp"
EXT_TARGET = "QuicknoteProbeControls"

APP_SOURCES = ["App", "Shared"]
EXT_SOURCES = ["ControlExtension", "Shared"]

SWIFT_FILES = "*.swift"


def gid(label: str) -> str:
    """Stable 24-hex Xcode object id for a label."""
    return hashlib.md5(label.encode("utf-8")).hexdigest()[:24].upper()


def swift_files(rel_dir: str) -> list[str]:
    directory = os.path.join(ROOT, rel_dir)
    try:
        names = sorted(os.listdir(directory))
    except FileNotFoundError:
        sys.stderr.write(f"missing source directory: {directory}\n")
        sys.exit(2)
    return [name for name in names if name.endswith(".swift")]


# ---------------------------------------------------------------------------
# Object collection
# ---------------------------------------------------------------------------

build_files: list[str] = []          # PBXBuildFile lines
file_refs: dict[str, str] = {}       # path -> id  (PBXFileReference lines)
sources_phases: dict[str, list[str]] = {}


def file_refs_path(rel_path: str) -> str:
    return gid(f"fileref:{rel_path}")


def add_swift_file(target: str, group_dir: str, name: str) -> None:
    rel_path = f"{group_dir}/{name}"
    label = name
    file_ref = file_refs_path(rel_path)
    build_id = gid(f"buildfile:{target}:{rel_path}")
    build_files.append(
        f"\t\t{build_id} /* {label} in Sources */ = {{isa = PBXBuildFile; "
        f"fileRef = {file_ref} /* {label} */; }};"
    )
    sources_phases.setdefault(target, []).append(f"{build_id} /* {label} in Sources */")
    # Register the display line (id already derived deterministically).
    file_refs[rel_path] = (
        f"\t\t{file_ref} /* {label} */ = {{isa = PBXFileReference; "
        f"lastKnownFileType = sourcecode.swift; path = {name}; "
        f'sourceTree = "<group>"; }};'
    )


for source_dir in APP_SOURCES:
    for name in swift_files(source_dir):
        add_swift_file(APP_TARGET, source_dir, name)

for source_dir in EXT_SOURCES:
    for name in swift_files(source_dir):
        add_swift_file(EXT_TARGET, source_dir, name)

# Info plists: referenced (for the Config group) but not in any build phase.
plist_refs: dict[str, str] = {}
for plist in ["Config/App-Info.plist", "Config/ControlExtension-Info.plist"]:
    object_id = gid(f"fileref:{plist}")
    plist_refs[plist] = object_id
    file_refs[plist] = (
        f"\t\t{object_id} /* {os.path.basename(plist)} */ = {{isa = PBXFileReference; "
        f"lastKnownFileType = text.plist.xml; path = {os.path.basename(plist)}; "
        f'sourceTree = "<group>"; }};'
    )

# ---------------------------------------------------------------------------
# Ids
# ---------------------------------------------------------------------------

main_group = gid("group:MAIN")
products_group = gid("group:Products")
app_group = gid("group:App")
shared_group = gid("group:Shared")
control_group = gid("group:ControlExtension")
core_group = gid("group:Core/Sources/Core")
config_group = gid("group:Config")

app_sources_phase = gid("phase:sources:app")
app_frameworks_phase = gid("phase:frameworks:app")
app_embed_phase = gid("phase:embed:app")
ext_sources_phase = gid("phase:sources:ext")
ext_frameworks_phase = gid("phase:frameworks:ext")

app_target_id = gid(f"target:{APP_TARGET}")
ext_target_id = gid(f"target:{EXT_TARGET}")
project_id = gid("project:QuicknoteProbe")
app_product = gid(f"product:{APP_TARGET}")
ext_product = gid(f"product:{EXT_TARGET}")
proxy_id = gid("proxy:app->ext")
dependency_id = gid("dependency:app->ext")
embed_build_file = gid(f"buildfile:{APP_TARGET}:embed:{EXT_TARGET}")

app_config_list = gid(f"configlist:{APP_TARGET}")
ext_config_list = gid(f"configlist:{EXT_TARGET}")
project_config_list = gid("configlist:project")
app_debug_cfg = gid(f"config:{APP_TARGET}:Debug")
app_release_cfg = gid(f"config:{APP_TARGET}:Release")
ext_debug_cfg = gid(f"config:{EXT_TARGET}:Debug")
ext_release_cfg = gid(f"config:{EXT_TARGET}:Release")
project_debug_cfg = gid("config:project:Debug")
project_release_cfg = gid("config:project:Release")


def group_entries_for(rel_dirs: list[str], group_label: str) -> list[str]:
    """Children list for a group: its swift files (deduplicated per label)."""
    entries = []
    for rel_dir in rel_dirs:
        if rel_dir != group_label:
            continue
        for name in swift_files(rel_dir):
            entries.append(f"{gid(f'fileref:{rel_dir}/{name}')} /* {name} */")
    return entries


# ---------------------------------------------------------------------------
# project.pbxproj assembly
# ---------------------------------------------------------------------------

lines: list[str] = []
lines.append("// !$*UTF8*$!")
lines.append("{")
lines.append("\tarchiveVersion = 1;")
lines.append("\tobjectVersion = 56;")
lines.append("\tclasses = {};")
lines.append("\tobjects = {")
lines.append("")
lines.append("/* Begin PBXBuildFile section */")
lines.extend(build_files)
lines.append(
    f"\t\t{embed_build_file} /* {EXT_TARGET}.appex in Embed Foundation Extensions */ "
    f"= {{isa = PBXBuildFile; fileRef = {ext_product} /* {EXT_TARGET}.appex */; "
    "settings = {ATTRIBUTES = (RemoveHeadersOnCopy, ); }; };"
)
for target in [APP_TARGET, EXT_TARGET]:
    lines.append(f"\t\t{gid('core-build:'+target)} = {{isa = PBXBuildFile; productRef = {gid('core-product:'+target)}; }};")
    lines.append(f"\t\t{gid('diagnostics-build:'+target)} = {{isa = PBXBuildFile; productRef = {gid('diagnostics-product:'+target)}; }};")
lines.append("/* End PBXBuildFile section */")
lines.append("")
lines.append("/* Begin PBXContainerItemProxy section */")
lines.append(
    f"\t\t{proxy_id} /* PBXContainerItemProxy */ = {{isa = PBXContainerItemProxy; "
    f"containerPortal = {project_id} /* Project object */; proxyType = 1; "
    f"remoteGlobalIDString = {ext_target_id}; remoteInfo = {EXT_TARGET}; }};"
)
lines.append("/* End PBXContainerItemProxy section */")
lines.append("")
lines.append("/* Begin PBXCopyFilesBuildPhase section */")
lines.append(
    f"\t\t{app_embed_phase} /* Embed Foundation Extensions */ = {{isa = PBXCopyFilesBuildPhase; "
    "buildActionMask = 2147483647; dstPath = \"\"; dstSubfolderSpec = 13; files = ("
)
lines.append(f"\t\t\t{embed_build_file} /* {EXT_TARGET}.appex in Embed Foundation Extensions */,")
lines.append("\t\t); name = \"Embed Foundation Extensions\"; runOnlyForDeploymentPostprocessing = 0; };")
lines.append("/* End PBXCopyFilesBuildPhase section */")
lines.append("")
lines.append("/* Begin PBXFileReference section */")
for rel_path in sorted(file_refs):
    lines.append(file_refs[rel_path])
lines.append(
    f"\t\t{app_product} /* {APP_TARGET}.app */ = {{isa = PBXFileReference; "
    f"explicitFileType = wrapper.application; includeInIndex = 0; path = {APP_TARGET}.app; "
    'sourceTree = BUILT_PRODUCTS_DIR; };'
)
lines.append(
    f"\t\t{ext_product} /* {EXT_TARGET}.appex */ = {{isa = PBXFileReference; "
    f"explicitFileType = \"wrapper.app-extension\"; includeInIndex = 0; path = {EXT_TARGET}.appex; "
    'sourceTree = BUILT_PRODUCTS_DIR; };'
)
lines.append("/* End PBXFileReference section */")
lines.append("")
lines.append("/* Begin PBXFrameworksBuildPhase section */")
lines.append(
    f"\t\t{app_frameworks_phase} /* Frameworks */ = {{isa = PBXFrameworksBuildPhase; "
    f"buildActionMask = 2147483647; files = ({gid('core-build:'+APP_TARGET)}, {gid('diagnostics-build:'+APP_TARGET)},); runOnlyForDeploymentPostprocessing = 0; }};"
)
lines.append(
    f"\t\t{ext_frameworks_phase} /* Frameworks */ = {{isa = PBXFrameworksBuildPhase; "
    f"buildActionMask = 2147483647; files = ({gid('core-build:'+EXT_TARGET)}, {gid('diagnostics-build:'+EXT_TARGET)},); runOnlyForDeploymentPostprocessing = 0; }};"
)
lines.append("/* End PBXFrameworksBuildPhase section */")
lines.append("")
lines.append("/* Begin PBXGroup section */")


def group(object_id: str, name: str, children: list[str], path: str | None = None) -> None:
    path_attr = f'path = "{path}"; ' if path else ""
    lines.append(
        f"\t\t{object_id} /* {name} */ = {{isa = PBXGroup; children = ("
    )
    for child in children:
        lines.append(f"\t\t\t{child},")
    lines.append(f"\t\t); {path_attr}sourceTree = \"<group>\"; }};")


app_children = group_entries_for(APP_SOURCES, "App")
shared_children = group_entries_for(APP_SOURCES, "Shared")
control_children = group_entries_for(EXT_SOURCES, "ControlExtension")
core_children = group_entries_for(APP_SOURCES, "Core/Sources/Core")
config_children = [
    f"{plist_refs['Config/App-Info.plist']} /* App-Info.plist */",
    f"{plist_refs['Config/ControlExtension-Info.plist']} /* ControlExtension-Info.plist */",
]

group(app_group, "App", app_children, path="App")
group(shared_group, "Shared", shared_children, path="Shared")
group(control_group, "ControlExtension", control_children, path="ControlExtension")
group(core_group, "Core", core_children, path="Core/Sources/Core")
group(config_group, "Config", config_children, path="Config")
group(products_group, "Products", [
    f"{app_product} /* {APP_TARGET}.app */",
    f"{ext_product} /* {EXT_TARGET}.appex */",
])
group(main_group, "", [
    f"{app_group} /* App */",
    f"{shared_group} /* Shared */",
    f"{control_group} /* ControlExtension */",
    f"{core_group} /* Core */",
    f"{config_group} /* Config */",
    f"{products_group} /* Products */",
])
lines.append("/* End PBXGroup section */")
lines.append("")
lines.append("/* Begin PBXNativeTarget section */")


def sources_phase(object_id: str, files: list[str]) -> str:
    rendered = "\n".join(f"\t\t\t\t{entry}," for entry in files)
    return (
        f"\t\t{object_id} /* Sources */ = {{isa = PBXSourcesBuildPhase; "
        "buildActionMask = 2147483647; files = (\n"
        f"{rendered}\n"
        "\t\t\t); runOnlyForDeploymentPostprocessing = 0; };"
    )


lines.append(f"\t\t{app_target_id} /* {APP_TARGET} */ = {{isa = PBXNativeTarget;")
lines.append(f"\t\t\tbuildConfigurationList = {app_config_list} /* Build configuration list for PBXNativeTarget \"{APP_TARGET}\" */;")
lines.append("\t\t\tbuildPhases = (")
lines.append(f"\t\t\t\t{app_sources_phase} /* Sources */,")
lines.append(f"\t\t\t\t{app_frameworks_phase} /* Frameworks */,")
lines.append(f"\t\t\t\t{app_embed_phase} /* Embed Foundation Extensions */,")
lines.append("\t\t\t);")
lines.append("\t\t\tbuildRules = ();")
lines.append(f"\t\t\tdependencies = (\n\t\t\t\t{dependency_id} /* PBXTargetDependency */,\n\t\t\t);")
lines.append(f"\t\t\tpackageProductDependencies = ({gid('core-product:'+APP_TARGET)}, {gid('diagnostics-product:'+APP_TARGET)},);")
lines.append(f"\t\t\tname = {APP_TARGET};")
lines.append(f"\t\t\tproductName = {APP_TARGET};")
lines.append(f"\t\t\tproductReference = {app_product} /* {APP_TARGET}.app */;")
lines.append("\t\t\tproductType = \"com.apple.product-type.application\";")
lines.append("\t\t};")
lines.append(f"\t\t{ext_target_id} /* {EXT_TARGET} */ = {{isa = PBXNativeTarget;")
lines.append(f"\t\t\tbuildConfigurationList = {ext_config_list} /* Build configuration list for PBXNativeTarget \"{EXT_TARGET}\" */;")
lines.append("\t\t\tbuildPhases = (")
lines.append(f"\t\t\t\t{ext_sources_phase} /* Sources */,")
lines.append(f"\t\t\t\t{ext_frameworks_phase} /* Frameworks */,")
lines.append("\t\t\t);")
lines.append("\t\t\tbuildRules = ();")
lines.append("\t\t\tdependencies = ();")
lines.append(f"\t\t\tpackageProductDependencies = ({gid('core-product:'+EXT_TARGET)}, {gid('diagnostics-product:'+EXT_TARGET)},);")
lines.append(f"\t\t\tname = {EXT_TARGET};")
lines.append(f"\t\t\tproductName = {EXT_TARGET};")
lines.append(f"\t\t\tproductReference = {ext_product} /* {EXT_TARGET}.appex */;")
lines.append("\t\t\tproductType = \"com.apple.product-type.app-extension\";")
lines.append("\t\t};")
lines.append("/* End PBXNativeTarget section */")
lines.append("")
lines.append("/* Begin PBXProject section */")
lines.append(f"\t\t{project_id} /* Project object */ = {{isa = PBXProject;")
lines.append("\t\t\tattributes = {")
lines.append("\t\t\t\tBuildIndependentTargetsInParallel = 1;")
lines.append("\t\t\t\tLastUpgradeCheck = 2700;")
lines.append("\t\t\t\tTargetAttributes = {")
lines.append(f"\t\t\t\t\t{app_target_id} = {{CreatedOnToolsVersion = 27.0;}};")
lines.append(f"\t\t\t\t\t{ext_target_id} = {{CreatedOnToolsVersion = 27.0;}};")
lines.append("\t\t\t\t};")
lines.append("\t\t\t};")
lines.append(f"\t\t\tbuildConfigurationList = {project_config_list} /* Build configuration list for PBXProject \"QuicknoteProbe\" */;")
lines.append('\t\t\tcompatibilityVersion = "Xcode 14.0";')
lines.append('\t\t\tdevelopmentRegion = en;')
lines.append("\t\t\thasScannedForEncodings = 0;")
lines.append("\t\t\tknownRegions = (en, Base,);")
lines.append(f"\t\t\tmainGroup = {main_group};")
lines.append(f"\t\t\tproductRefGroup = {products_group} /* Products */;")
lines.append(f"\t\t\tpackageReferences = ({gid('local-core-package')}, {gid('local-diagnostics-package')},);")
lines.append('\t\t\tprojectDirPath = "";')
lines.append('\t\t\tprojectRoot = "";')
lines.append(f"\t\t\ttargets = (\n\t\t\t\t{app_target_id} /* {APP_TARGET} */,\n\t\t\t\t{ext_target_id} /* {EXT_TARGET} */,\n\t\t\t);")
lines.append("\t\t};")
lines.append("/* End PBXProject section */")
lines.append("")
lines.append("/* Begin PBXSourcesBuildPhase section */")
lines.append(sources_phase(app_sources_phase, sources_phases[APP_TARGET]))
lines.append(sources_phase(ext_sources_phase, sources_phases[EXT_TARGET]))
lines.append("/* End PBXSourcesBuildPhase section */")
lines.append("")
lines.append("/* Begin PBXTargetDependency section */")
lines.append(
    f"\t\t{dependency_id} /* PBXTargetDependency */ = {{isa = PBXTargetDependency; "
    f"target = {ext_target_id} /* {EXT_TARGET} */; targetProxy = {proxy_id} /* PBXContainerItemProxy */; }};"
)
lines.append("/* End PBXTargetDependency section */")
lines.append("")
lines.append("/* Begin XCBuildConfiguration section */")


def config(object_id: str, name: str, settings: dict[str, object], base: str = "") -> str:
    out = [f"\t\t{object_id} /* {name} */ = {{isa = XCBuildConfiguration;"]
    if base:
        out.append(f"\t\t\tbaseConfigurationReference = {base};")
    out.append("\t\t\tbuildSettings = {")
    for key, value in settings.items():
        if isinstance(value, bool):
            rendered = "YES" if value else "NO"
        elif isinstance(value, list):
            rendered = "(" + ", ".join(f'"{item}"' for item in value) + ",)"
        else:
            rendered = f'"{value}"'
        out.append(f"\t\t\t\t{key} = {rendered};")
    out.append("\t\t\t};")
    out.append(f'\t\t\tname = "{name}";')
    out.append("\t\t};")
    return "\n".join(out)


project_settings = {
    "ALWAYS_SEARCH_USER_PATHS": False,
    "IPHONEOS_DEPLOYMENT_TARGET": "26.0",
    "SDKROOT": "iphoneos",
    "QUICKNOTE_APP_ID": "com.example.quicknote",
    "SWIFT_VERSION": "6.0",
}
lines.append(config(project_debug_cfg, "Debug", project_settings))
lines.append(config(project_release_cfg, "Release", project_settings))

app_settings = {
    "CODE_SIGN_STYLE": "Automatic",
    "CODE_SIGN_ENTITLEMENTS": "Config/Quicknote.entitlements",
    "GENERATE_INFOPLIST_FILE": False,
    "INFOPLIST_FILE": "Config/App-Info.plist",
    "LD_RUNPATH_SEARCH_PATHS": ["$(inherited)", "@executable_path/Frameworks"],
    "PRODUCT_BUNDLE_IDENTIFIER": "$(QUICKNOTE_APP_ID)",
    "PRODUCT_NAME": "$(TARGET_NAME)",
    # Receiver base URL (https only). Empty means Send fails closed as not
    # configured; supply it at build time, e.g. QUICKNOTE_RECEIVER_URL=https://<host>.
    "QUICKNOTE_RECEIVER_URL": "",
    "SWIFT_STRICT_CONCURRENCY": "complete",
    "SWIFT_TREAT_WARNINGS_AS_ERRORS": True,
    "TARGETED_DEVICE_FAMILY": "1",
}
lines.append(config(app_debug_cfg, "Debug", app_settings))
lines.append(config(app_release_cfg, "Release", app_settings))

ext_settings = {
    "CODE_SIGN_STYLE": "Automatic",
    "CODE_SIGN_ENTITLEMENTS": "Config/Quicknote.entitlements",
    "GENERATE_INFOPLIST_FILE": False,
    "INFOPLIST_FILE": "Config/ControlExtension-Info.plist",
    "LD_RUNPATH_SEARCH_PATHS": ["$(inherited)", "@executable_path/Frameworks", "@executable_path/../../Frameworks"],
    "PRODUCT_BUNDLE_IDENTIFIER": "$(QUICKNOTE_APP_ID).controls",
    "PRODUCT_NAME": "$(TARGET_NAME)",
    "SKIP_INSTALL": True,
    "SWIFT_STRICT_CONCURRENCY": "complete",
    "SWIFT_TREAT_WARNINGS_AS_ERRORS": True,
    "TARGETED_DEVICE_FAMILY": "1",
}
lines.append(config(ext_debug_cfg, "Debug", ext_settings))
lines.append(config(ext_release_cfg, "Release", ext_settings))
lines.append("/* End XCBuildConfiguration section */")
lines.append("")
lines.append("/* Begin XCConfigurationList section */")


def config_list(object_id: str, target_name: str | None, debug: str, release: str) -> None:
    comment = f"Build configuration list for PBXNativeTarget \"{target_name}\"" if target_name else 'Build configuration list for PBXProject "QuicknoteProbe"'
    lines.append(f"\t\t{object_id} /* {comment} */ = {{isa = XCConfigurationList;")
    lines.append("\t\t\tbuildConfigurations = (")
    lines.append(f"\t\t\t\t{debug} /* Debug */,")
    lines.append(f"\t\t\t\t{release} /* Release */,")
    lines.append("\t\t\t);")
    lines.append('\t\t\tdefaultConfigurationIsVisible = 0;')
    lines.append('\t\t\tdefaultConfigurationName = Release;')
    lines.append("\t\t};",)


config_list(app_config_list, APP_TARGET, app_debug_cfg, app_release_cfg)
config_list(ext_config_list, EXT_TARGET, ext_debug_cfg, ext_release_cfg)
config_list(project_config_list, None, project_debug_cfg, project_release_cfg)
lines.append("/* End XCConfigurationList section */")
lines.append(f"\t\t{gid('local-core-package')} = {{isa = XCLocalSwiftPackageReference; relativePath = Core; }};")
lines.append(f"\t\t{gid('local-diagnostics-package')} = {{isa = XCLocalSwiftPackageReference; relativePath = Diagnostics; }};")
for target in [APP_TARGET, EXT_TARGET]:
    lines.append(f"\t\t{gid('core-product:'+target)} = {{isa = XCSwiftPackageProductDependency; productName = Core; }};")
    lines.append(f"\t\t{gid('diagnostics-product:'+target)} = {{isa = XCSwiftPackageProductDependency; productName = BoundedDiagnostics; }};")
lines.append("\t};")
lines.append(f"\trootObject = {project_id} /* Project object */;")
lines.append("}")

# ---------------------------------------------------------------------------
# Shared scheme
# ---------------------------------------------------------------------------

scheme = f"""<?xml version="1.0" encoding="UTF-8"?>
<Scheme
   LastUpgradeVersion = "2700"
   version = "1.7">
   <BuildAction
      parallelizeBuildables = "YES"
      buildImplicitDependencies = "YES">
      <BuildActionEntries>
         <BuildActionEntry
            buildForTesting = "YES"
            buildForRunning = "YES"
            buildForProfiling = "YES"
            buildForArchiving = "YES"
            buildForAnalyzing = "YES">
            <BuildableReference
               BuildableIdentifier = "primary"
               BlueprintIdentifier = "{app_target_id}"
               BuildableName = "{APP_TARGET}.app"
               BlueprintName = "{APP_TARGET}"
               ReferencedContainer = "container:{PROJECT_NAME}.xcodeproj">
            </BuildableReference>
         </BuildActionEntry>
      </BuildActionEntries>
   </BuildAction>
   <TestAction
      buildConfiguration = "Debug"
      selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
      selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
      shouldUseLaunchSchemeArgsEnv = "YES"
      shouldAutocreateTestPlan = "YES">
   </TestAction>
   <LaunchAction
      buildConfiguration = "Debug"
      selectedDebuggerIdentifier = "Xcode.DebuggerFoundation.Debugger.LLDB"
      selectedLauncherIdentifier = "Xcode.DebuggerFoundation.Launcher.LLDB"
      launchStyle = "0"
      useCustomWorkingDirectory = "NO"
      ignoresPersistentStateOnLaunch = "NO"
      debugDocumentVersioning = "YES"
      debugServiceExtension = "internal"
      allowLocationSimulation = "YES">
      <BuildableProductRunnable
         runnableDebuggingMode = "0">
         <BuildableReference
            BuildableIdentifier = "primary"
            BlueprintIdentifier = "{app_target_id}"
            BuildableName = "{APP_TARGET}.app"
            BlueprintName = "{APP_TARGET}"
            ReferencedContainer = "container:{PROJECT_NAME}.xcodeproj">
         </BuildableReference>
      </BuildableProductRunnable>
   </LaunchAction>
   <ProfileAction
      buildConfiguration = "Release"
      shouldUseLaunchSchemeArgsEnv = "YES"
      savedToolIdentifier = ""
      useCustomWorkingDirectory = "NO"
      debugDocumentVersioning = "YES">
      <BuildableProductRunnable
         runnableDebuggingMode = "0">
         <BuildableReference
            BuildableIdentifier = "primary"
            BlueprintIdentifier = "{app_target_id}"
            BuildableName = "{APP_TARGET}.app"
            BlueprintName = "{APP_TARGET}"
            ReferencedContainer = "container:{PROJECT_NAME}.xcodeproj">
         </BuildableReference>
      </BuildableProductRunnable>
   </ProfileAction>
   <AnalyzeAction
      buildConfiguration = "Debug">
   </AnalyzeAction>
   <ArchiveAction
      buildConfiguration = "Release"
      revealArchiveInOrganizer = "YES">
   </ArchiveAction>
</Scheme>
"""

# ---------------------------------------------------------------------------
# Write outputs
# ---------------------------------------------------------------------------

project_dir = os.path.join(ROOT, f"{PROJECT_NAME}.xcodeproj")
os.makedirs(project_dir, exist_ok=True)
with open(os.path.join(project_dir, "project.pbxproj"), "w", encoding="utf-8") as handle:
    handle.write("\n".join(lines) + "\n")

scheme_dir = os.path.join(project_dir, "xcshareddata", "xcschemes")
os.makedirs(scheme_dir, exist_ok=True)
with open(os.path.join(scheme_dir, f"{APP_TARGET}.xcscheme"), "w", encoding="utf-8") as handle:
    handle.write(scheme)

print(f"generated {PROJECT_NAME}.xcodeproj")
print(f"  {APP_TARGET}: {len(sources_phases[APP_TARGET])} swift files")
print(f"  {EXT_TARGET}: {len(sources_phases[EXT_TARGET])} swift files")
