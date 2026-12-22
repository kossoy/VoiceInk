from pathlib import Path
import subprocess
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[1] / "metal-sources.sh"
NAMES = ["Kernels.metal", "Alignment.metal", "Compact.metal"]
MANIFEST = """// comment
let package = Package(targets: [.target(name: "CohereMetal",
    resources: [.copy("Kernels.metal"), .copy("Alignment.metal"), .copy("Compact.metal")])])
"""


class MetalSourcesTests(unittest.TestCase):
    def setUp(self):
        temporary = tempfile.TemporaryDirectory()
        self.addCleanup(temporary.cleanup)
        self.root = Path(temporary.name)
        (self.root / "VoiceInk").mkdir()
        self.resolved = self.root / "VoiceInk.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved"
        self.resolved.parent.mkdir(parents=True)
        self.resolved.write_text('{"pins": [{"identity" : "cohere-metal"}]}')
        self.package = self.root / "packages/checkouts/cohere-metal"
        self.sources = self.package / "Sources/CohereMetal"
        self.sources.mkdir(parents=True)
        (self.package / "Package.swift").write_text(MANIFEST)
        for name in NAMES:
            (self.sources / name).write_text(f"// {name}\n")
            (self.sources / name).chmod(0o444)
        self.bundle = self.root / "VoiceInk.app/Contents/Resources/cohere-metal_CohereMetal.bundle/Contents"
        self.bundle.mkdir(parents=True)

    def run_script(self, *arguments):
        return subprocess.run(["bash", SCRIPT, *arguments], cwd=self.root, capture_output=True, text=True)

    def test_excludes_exactly_the_declared_sources(self):
        result = self.run_script("excluded", "packages")
        self.assertEqual((result.returncode, result.stdout.split()), (0, NAMES), result.stderr)

    def test_install_ships_sources_and_can_run_twice(self):
        for _ in range(2):
            result = self.run_script("install", "packages", "VoiceInk.app")
            self.assertEqual(result.returncode, 0, result.stderr)
        for name in NAMES:
            self.assertEqual((self.bundle / "Resources" / name).read_text(), f"// {name}\n")

    def test_does_nothing_without_the_dependency(self):
        self.resolved.write_text('{"pins": []}')
        for arguments in (("excluded", "packages"), ("install", "packages", "VoiceInk.app")):
            result = self.run_script(*arguments)
            self.assertEqual((result.returncode, result.stdout), (0, ""), result.stderr)
        self.assertFalse((self.bundle / "Resources").exists())

    def test_rejects_a_name_used_by_another_package(self):
        other = self.root / "packages/checkouts/mlx/Kernels.metal"
        other.parent.mkdir()
        other.write_text("")
        result = self.run_script("excluded", "packages")
        self.assertEqual(result.returncode, 1)
        self.assertIn("not unique", result.stderr)

    def test_rejects_changed_packaging(self):
        (self.package / "Package.swift").write_text(MANIFEST.replace(".copy(", ".process("))
        self.assertEqual(self.run_script("excluded", "packages").returncode, 1)

    def test_rejects_missing_source_or_bundle(self):
        self.assertEqual(self.run_script("install", "packages", "Other.app").returncode, 1)
        (self.sources / "Compact.metal").unlink()
        self.assertEqual(self.run_script("excluded", "packages").returncode, 1)


if __name__ == "__main__":
    unittest.main()
