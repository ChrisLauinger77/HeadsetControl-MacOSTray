import copy
import importlib.util
from pathlib import Path
import sys
import unittest
import tempfile
import subprocess
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
import native_contract as native
from xcode_project import PROJECT_PATH, read_project
from test_release_artifact import PLIST, provenance_fixture
spec = importlib.util.spec_from_file_location("native_builder", Path(native.__file__).with_name("build-native-app.py"))
builder = importlib.util.module_from_spec(spec)
spec.loader.exec_module(builder)
spec = importlib.util.spec_from_file_location("xcode_selector", Path(native.__file__).with_name("select-xcode.py"))
selector = importlib.util.module_from_spec(spec)
spec.loader.exec_module(selector)

XCODE_FLOOR = {"version": "27.2", "build": "27B52"}


def commands(minimum="14.0", platform="1"):
    return f"""fixture:
Load command 0
      cmd LC_BUILD_VERSION
 platform {platform}
    minos {minimum}
      sdk 26.2
Load command 1
      cmd LC_UUID
     uuid 12345678-1234-1234-1234-123456789ABC
"""


class NativeContractTests(unittest.TestCase):
    def test_intel_tests_require_a_working_rosetta_runtime_on_arm_hosts(self):
        with patch.object(builder.platform, "machine", return_value="arm64"):
            with patch.object(builder, "run") as run:
                self.assertEqual(builder.test_triple("arm64"), "arm64-apple-macosx14.0")
                run.assert_not_called()
                self.assertEqual(builder.test_triple("x86_64"), "x86_64-apple-macosx14.0")
                run.assert_called_once_with("/usr/bin/arch", "-x86_64", "/usr/bin/true")
            with patch.object(builder, "run", side_effect=subprocess.CalledProcessError(1, "arch")):
                with self.assertRaisesRegex(ValueError, "Rosetta 2"):
                    builder.test_triple("x86_64")
        with patch.object(builder.platform, "machine", return_value="x86_64"):
            with self.assertRaisesRegex(ValueError, "Unsupported"):
                builder.test_triple("arm64")

    def test_build_number_validation(self):
        for value in ("260906.1700", "1", "1.2.3"):
            with self.subTest(value=value):
                self.assertEqual(builder.build_number(value), value)
        for value in ("", "260906.1700.1.2", "v3.1.0", "260906-1700", "1.two"):
            with self.subTest(value=value), self.assertRaisesRegex(
                    builder.argparse.ArgumentTypeError, "dot-separated numeric"):
                builder.build_number(value)

    def test_xcode_floor_applies_to_release_provenance(self):
        with patch.dict(native.CONTRACT, minimum_xcode=XCODE_FLOOR):
            baseline = {**provenance_fixture(), "xcode": XCODE_FLOOR}
            native.validate_provenance(baseline, PLIST)
            for version, build in (("27.2.0", "27B52"), ("27.2", "27B100"), ("27.2.1", "27B53"),
                                   ("27.10", "27J10"), ("28.0", "28A25a")):
                with self.subTest(version=version, build=build):
                    later = {**baseline, "xcode": {"version": version, "build": build}}
                    native.validate_provenance(later, PLIST)
                    with self.assertRaisesRegex(ValueError, "provenance mismatch: xcode"):
                        native.compare_provenance(baseline, later)
            for version, build in (("27.1", "27A9275"), ("27.2", "27B48"), ("27.2", "27B5028f"),
                                   ("27.3", "unknown")):
                with self.subTest(version=version, build=build), self.assertRaisesRegex(ValueError, "Xcode"):
                    native.validate_provenance({**baseline, "xcode": {"version": version, "build": build}}, PLIST)

    def test_xcode_selection_keeps_the_floor_when_present_and_falls_forward(self):
        installations = {
            "Xcode_27.1.app": "Xcode 27.1\nBuild version 27A9275",
            "Xcode_27.2_Release_Candidate.app": "Xcode 27.2\nBuild version 27B48",
            "Xcode_27.2.app": "Xcode 27.2\nBuild version 27B52",
            "Xcode_27.3.app": "Xcode 27.3\nBuild version 27C10",
        }

        def probe(*args, env):
            self.assertEqual(args, ("xcodebuild", "-version"))
            return installations[Path(env["DEVELOPER_DIR"]).parents[1].name]

        with tempfile.TemporaryDirectory() as directory, patch.dict(native.CONTRACT, minimum_xcode=XCODE_FLOOR), \
                patch.object(native, "run", side_effect=probe), patch("sys.stderr"):
            apps = Path(directory).resolve()
            for name in installations:
                binary = apps / name / "Contents/Developer/usr/bin/xcodebuild"
                binary.parent.mkdir(parents=True)
                binary.touch()
            (apps / "Xcode.app").symlink_to(apps / "Xcode_27.1.app")
            self.assertEqual(selector.select_xcode(apps), apps / "Xcode_27.2.app/Contents/Developer")
            (apps / "Xcode_27.2.app/Contents/Developer/usr/bin/xcodebuild").unlink()
            self.assertEqual(selector.select_xcode(apps), apps / "Xcode_27.3.app/Contents/Developer")
            (apps / "Xcode_27.3.app/Contents/Developer/usr/bin/xcodebuild").unlink()
            with self.assertRaisesRegex(ValueError, "No Xcode 27.2.*27B52"):
                selector.select_xcode(apps)

    def test_deployment_commands(self):
        self.assertEqual(native.load_commands(commands())["minimum_macos"], "14.0")
        for minimum in ("14.6", "15.0", "26.0"):
            with self.subTest(minimum=minimum), self.assertRaisesRegex(ValueError, "above"):
                native.load_commands(commands(minimum))
        with self.assertRaisesRegex(ValueError, "platform"):
            native.load_commands(commands(platform="2"))
        for output in ("", commands() + commands()):
            with self.assertRaisesRegex(ValueError, "one macOS deployment"):
                native.load_commands(output)

    def test_load_paths_and_versions(self):
        for arch in sorted(native.ARCHES):
            info = provenance_fixture(arch=arch)["slices"][arch]["application"]
            native.check_linkage(info, arch, "app")
            for path in ("/opt/homebrew/opt/hidapi/lib/libhidapi.0.dylib",
                         "/usr/local/opt/hidapi/lib/libhidapi.0.dylib",
                         "/opt/homebrew/Cellar/hidapi/0.15.0/lib/libhidapi.0.dylib",
                         "/private/tmp/build/libhidapi.0.dylib", "@rpath/libhidapi.0.dylib",
                         "@loader_path/../Frameworks/libhidapi.0.dylib", "libhidapi.dylib",
                         "/usr/local/lib/libheadsetcontrol.dylib", "/usr/lib/libUnexpected.dylib",
                         "/System/Library/Frameworks/NewFramework.framework/Versions/A/NewFramework"):
                wrong = copy.deepcopy(info)
                wrong["dependencies"][path] = "0.15.0"
                with self.subTest(path=path), self.assertRaisesRegex(ValueError, "Unexpected"):
                    native.check_linkage(wrong, arch, "app")
            wrong = copy.deepcopy(info)
            wrong["rpaths"] = ["/Users/builder/lib"]
            with self.assertRaisesRegex(ValueError, "search paths"):
                native.check_linkage(wrong, arch, "app")

    def test_missing_and_incompatible_provenance(self):
        valid = provenance_fixture()
        native.validate_provenance(valid, PLIST, "a" * 40)
        for key in ("schema", "application_revision", "headsetcontrol", "hidapi", "xcode", "swift", "clang", "sdk", "macos", "slices", "bundle"):
            wrong = copy.deepcopy(valid)
            del wrong[key]
            with self.subTest(key=key), self.assertRaises(ValueError):
                native.validate_provenance(wrong, PLIST)
        with self.assertRaisesRegex(ValueError, "application revision"):
            native.validate_provenance(valid, PLIST, "d" * 40)
        with self.assertRaisesRegex(ValueError, "Audit-only"):
            native.validate_provenance({**valid, "audit_only": True}, PLIST)
        for dependency in ("headsetcontrol", "hidapi"):
            for field in ("revision", "version"):
                wrong = copy.deepcopy(valid)
                wrong[dependency][field] = "different"
                with self.subTest(dependency=dependency, field=field), self.assertRaisesRegex(ValueError, dependency):
                    native.validate_provenance(wrong, PLIST)
        for dependency in ("headsetcontrol", "hidapi"):
            wrong = copy.deepcopy(valid)
            wrong["slices"]["arm64"]["native"][dependency]["minimum_macos"] = "14.6"
            with self.subTest(dependency=dependency), self.assertRaisesRegex(ValueError, "deployment"):
                native.validate_provenance(wrong, PLIST)
        for key, value in (("kind", "dylib"), ("architecture", "x86_64"),
                           ("object_count", 0), ("object_count", True), ("sha256", "invalid")):
            wrong = copy.deepcopy(valid)
            wrong["slices"]["arm64"]["native"]["hidapi"][key] = value
            with self.subTest(key=key, value=value), self.assertRaises(ValueError):
                native.validate_provenance(wrong, PLIST)
        with self.assertRaisesRegex(ValueError, "unsupported build provenance"):
            native.validate_provenance({**valid, "schema": 1}, PLIST)

    def test_observation_runtime_requires_the_exact_system_install_name(self):
        for arch in sorted(native.ARCHES):
            data = provenance_fixture(arch=arch)
            info = data["slices"][arch]["application"]
            info["dependencies"]["/usr/lib/swift/libswiftObservation.dylib"] = "1.0.0"
            native.check_linkage(info, arch, "app")
            native.validate_provenance(data, PLIST)
            for path in ("/opt/homebrew/lib/libswiftObservation.dylib",
                         "/usr/local/lib/libswiftObservation.dylib",
                         "@rpath/libswiftObservation.dylib",
                         "@executable_path/../Frameworks/libswiftObservation.dylib",
                         "/usr/lib/libswiftObservation.dylib",
                         "/usr/lib/swift/libswiftUnexpected.dylib"):
                wrong = copy.deepcopy(data)
                wrong["slices"][arch]["application"]["dependencies"][path] = "1.0.0"
                with self.subTest(arch=arch, path=path), self.assertRaisesRegex(ValueError, "Unexpected"):
                    native.validate_provenance(wrong, PLIST)

    def test_cross_architecture_provenance(self):
        left = provenance_fixture()
        right = provenance_fixture(arch="x86_64")
        native.compare_provenance(left, right)
        for field in ("application_revision", "headsetcontrol", "hidapi", "xcode", "swift", "clang", "sdk", "macos", "bundle"):
            wrong = copy.deepcopy(right)
            wrong[field] = "different"
            with self.subTest(field=field), self.assertRaisesRegex(ValueError, field):
                native.compare_provenance(left, wrong)

    def test_final_slice_must_match_inspected_input(self):
        data = provenance_fixture()
        with patch.object(native, "architectures", return_value={"arm64", "x86_64"}):
            with self.assertRaisesRegex(ValueError, "architectures"):
                native.validate_executable("fixture", data)
        original = data["slices"]["arm64"]["application"]
        for key, value in (("uuid", "87654321-1234-1234-1234-123456789ABC"),
                           ("minimum_macos", "13.0"), ("dependencies", {})):
            with patch.object(native, "architectures", return_value={"arm64"}), \
                    patch.object(native, "inspect", return_value={**original, key: value}):
                with self.subTest(key=key), self.assertRaisesRegex(ValueError, "slice identity"):
                    native.validate_executable("fixture", data)

    def test_static_embedding_requires_defined_symbols(self):
        info = provenance_fixture()["slices"]["arm64"]["application"]
        names = ("hsc_discover", "hsc_free_headsets", "hsc_get_battery", "hsc_get_sidetone_mode", "hsc_version", "hid_init", "hid_exit",
                 "hid_enumerate", "hid_open_path", "hid_close", "hid_version_str")
        defined = "\n".join(f"000000 T _{name}" for name in names)
        with patch.object(native, "load_commands", return_value=info):
            with patch.object(native, "run", side_effect=["load commands", defined, ""]):
                self.assertEqual(native.inspect("fixture", "arm64", "app"), info)
            for name in names:
                for symbols in (defined.replace(f"T _{name}", f"U _{name}"), defined + f"\n000000 T _{name}"):
                    with patch.object(native, "run", side_effect=["load commands", symbols]):
                        with self.subTest(name=name), self.assertRaisesRegex(ValueError, "not embedded exactly once"):
                            native.inspect("fixture", "arm64", "app")
            with patch.object(native, "run", side_effect=["load commands", defined, "_hid_read_timeout"]):
                with self.assertRaisesRegex(ValueError, "unresolved HIDAPI"):
                    native.inspect("fixture", "arm64", "app")

    def test_native_probe_checks_versions_and_loaded_runtime(self):
        with tempfile.TemporaryDirectory() as directory:
            work = Path(directory)
            prefix = work / "arm64"
            loaded = work / "native-probe-arm64"
            environment = {}
            versions = f"{builder.CONTRACT['headsetcontrol']['version']}\n{builder.CONTRACT['hidapi']['version']}"
            valid = f"{versions}\n{loaded}"
            with patch.object(builder, "command") as command, \
                    patch.object(builder, "run", side_effect=["/fixture/SDK", valid]) as run:
                builder.verify_test_runtime(work, prefix, "/fixture/clang", "arm64", environment)
                self.assertIn("-mmacosx-version-min=14.0", command.call_args.args)
                self.assertIn(prefix / "lib/libhidapi.a", command.call_args.args)
                self.assertNotIn("-lhidapi", command.call_args.args)
                self.assertEqual(run.call_args.kwargs["env"], environment)
            for wrong in (f"0.0.0\n{builder.CONTRACT['hidapi']['version']}\n{loaded}",
                          f"{builder.CONTRACT['headsetcontrol']['version']}\n0.0.0\n{loaded}",
                          f"{versions}\n/opt/homebrew/lib/libhidapi.0.dylib",
                          f"{versions}\n{prefix}/lib/libhidapi.0.dylib"):
                with patch.object(builder, "command"), patch.object(builder, "run", side_effect=["/fixture/SDK", wrong]):
                    with self.assertRaisesRegex(ValueError, "runtime differs"):
                        builder.verify_test_runtime(work, prefix, "/fixture/clang", "arm64", environment)

    def test_workflows_share_build_contract(self):
        root = Path(__file__).resolve().parents[2]
        for name in ("ci.yml", "release.yml"):
            workflow = (root / ".github/workflows" / name).read_text()
            self.assertIn("scripts/build-native-app.py", workflow)
            self.assertIn("scripts/select-xcode.py", workflow)
            self.assertIn('echo "DEVELOPER_DIR=$developer_dir" >> "$GITHUB_ENV"', workflow)
            self.assertNotIn("DEVELOPER_DIR: /Applications/", workflow)
            self.assertNotIn("--HEAD", workflow)
            self.assertNotIn("--skip-tests", workflow)
            self.assertNotIn("--audit-toolchain", workflow)
        project = read_project((root / PROJECT_PATH).read_text())
        for settings in (project["build-settings"], project["targets"][0]["build-settings"]):
            self.assertEqual(settings["MACOSX_DEPLOYMENT_TARGET"], native.CONTRACT["macos"])
        release = (root / ".github/workflows/release.yml").read_text()
        self.assertIn("build_number: ${{ steps.build-number.outputs.value }}", release)
        self.assertIn('TZ: Europe/Berlin', release)
        self.assertIn('--build-number "${{ needs.validate.outputs.build_number }}"', release)

    def test_release_workflow_separates_candidate_and_publication(self):
        release = (Path(__file__).resolve().parents[2] / ".github/workflows/release.yml").read_text()
        import re
        parts = re.split(r"^  ([\w-]+):\n", release.split("\njobs:\n", 1)[1], flags=re.MULTILINE)
        jobs = dict(zip(parts[1::2], parts[2::2]))
        self.assertEqual(list(jobs), ["validate", "build", "package", "approve-and-tag", "publish", "request-cask-update"])
        # Only a manual run starts a release; tag pushes no longer publish anything.
        triggers = release.split("\npermissions:", 1)[0]
        self.assertIn("workflow_dispatch:", triggers)
        self.assertNotIn("push:", triggers)
        self.assertIn("sha: ${{ github.sha }}", jobs["validate"])
        # Candidate jobs never receive write permissions or publication secrets.
        for name in ("validate", "build", "package"):
            self.assertNotIn("permissions:", jobs[name])
            self.assertNotIn("secrets.", jobs[name])
            self.assertNotIn("publishRelease", jobs[name])
        self.assertIn("name: release-assets", jobs["package"])
        self.assertIn("retention-days: 30", jobs["package"])
        self.assertIn("candidateSummary", jobs["package"])
        # The tag is created only after approval of the release environment, from validated values.
        approval = jobs["approve-and-tag"]
        self.assertIn("needs: [validate, package]", approval)
        self.assertIn("environment: release", approval)
        self.assertIn("contents: write", approval)
        self.assertNotIn("secrets.", approval)
        for value in ("needs.validate.outputs.tag", "needs.validate.outputs.sha", "context.runId"):
            self.assertIn(value, approval)
        self.assertIn("persist-credentials: false", approval)
        self.assertIn("ensureReleaseTag", approval)
        script = approval.split("          script: |\n", 1)[1]
        self.assertNotIn("${{", script)
        # Publication waits for the tag, reuses this run's candidate and never rebuilds it.
        self.assertIn("needs: [validate, approve-and-tag]", jobs["publish"])
        self.assertNotIn("if:", jobs["publish"])
        for builder in ("build-native-app.py", "create-universal-app.sh", "upload-artifact", "writeCandidate"):
            self.assertNotIn(builder, jobs["publish"])
        for check in ("verifyReleaseTag", "verifyCandidateFiles", "name: release-assets"):
            self.assertIn(check, jobs["publish"])
        self.assertNotIn("run-id:", jobs["publish"])
        self.assertIn("needs: publish", jobs["request-cask-update"])
        self.assertIn("needs.publish.result == 'success'", jobs["request-cask-update"])


@unittest.skipUnless(sys.platform == "darwin", "Archive inspection requires Mach-O tooling")
class NativeArchiveTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory(prefix="headset static archive fixtures ")
        self.addCleanup(temporary.cleanup)
        self.directory = Path(temporary.name)

    def archive(self, arch, minimums=("14.0", "14.0")):
        directory = self.directory / arch
        directory.mkdir(exist_ok=True)
        objects = []
        for index, minimum in enumerate(minimums):
            source = directory / f"object{index}.c"
            source.write_text(f"int object{index}(void) {{ return {index}; }}\n")
            obj = source.with_suffix(".o")
            subprocess.run(["xcrun", "clang", "-arch", arch, f"-mmacosx-version-min={minimum}",
                            "-c", str(source), "-o", str(obj)], check=True, capture_output=True)
            objects.append(obj)
        archive = directory / "libhidapi.a"
        subprocess.run(["xcrun", "ar", "rcs", str(archive), *map(str, objects)], check=True, capture_output=True)
        return archive

    def test_static_archives_required_for_each_architecture(self):
        for arch in sorted(native.ARCHES):
            archive = self.archive(arch)
            info = native.inspect_static_archive(archive, arch)
            self.assertEqual(info["architecture"], arch)
            self.assertEqual(info["kind"], "static-archive")
            self.assertEqual(info["object_count"], 2)
            self.assertEqual(info["sha256"], native.digest(archive))
            self.assertEqual(info["minimum_macos"], "14.0")
            with self.assertRaisesRegex(ValueError, "architecture"):
                native.inspect_static_archive(archive, "x86_64" if arch == "arm64" else "arm64")
            prefix = self.directory / f"stage-{arch}"
            (prefix / "lib").mkdir(parents=True)
            (prefix / "lib/libheadsetcontrol.a").write_bytes(archive.read_bytes())
            # A dylib is not an acceptable substitute for the missing static HIDAPI archive.
            (prefix / "lib/libhidapi.0.dylib").write_bytes(b"dylib")
            with self.assertRaisesRegex(ValueError, "Missing static archive.*libhidapi.a"):
                native.inspect_native(prefix, arch)
            (prefix / "lib/libhidapi.a").write_bytes(archive.read_bytes())
            self.assertEqual(set(native.inspect_native(prefix, arch)), {"headsetcontrol", "hidapi"})

    def test_every_archive_object_must_meet_floor(self):
        for arch in sorted(native.ARCHES):
            archive = self.archive(arch, ("14.0", "14.6"))
            with self.subTest(arch=arch), self.assertRaisesRegex(ValueError, "above 14.0"):
                native.inspect_static_archive(archive, arch)

    def test_uninspectable_archive_members_fail_closed(self):
        archive = self.archive("arm64")
        with patch.object(native, "run", side_effect=[commands(), "object0.o\nobject1.o"]):
            with patch.object(native, "architectures", return_value={"arm64"}):
                with self.assertRaisesRegex(ValueError, "Not every static archive object"):
                    native.inspect_static_archive(archive, "arm64")


if __name__ == "__main__":
    unittest.main()
