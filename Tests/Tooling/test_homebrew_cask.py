import importlib.util
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile
import unittest

SCRIPT = Path(__file__).resolve().parents[2] / "script/render_homebrew_cask.py"
spec = importlib.util.spec_from_file_location("render_homebrew_cask", SCRIPT)
cask_renderer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(cask_renderer)

ARM64_SHA = "a" * 64
X86_64_SHA = "b" * 64


class HomebrewCaskTests(unittest.TestCase):
    def run_cli(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(SCRIPT), *args],
            capture_output=True,
            text=True,
        )

    def test_dual_arch_ad_hoc_renders_expected_cask(self):
        result = self.run_cli(
            "--version", "0.3.0",
            "--arm64-sha256", ARM64_SHA,
            "--x86-64-sha256", X86_64_SHA,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stderr, "")
        expected = (
            'cask "bipara" do\n'
            '  arch arm: "arm64", intel: "x86_64"\n'
            "\n"
            '  version "0.3.0"\n'
            f'  sha256 arm:   "{ARM64_SHA}",\n'
            f'         intel: "{X86_64_SHA}"\n'
            "\n"
            '  url "https://github.com/willaaaaaaaaa/bipara/releases/download/v#{version}/Bipara-#{version}-#{arch}.dmg"\n'
            '  name "Bipara"\n'
            '  desc "LLM-powered English-Chinese translation and bilingual reading app"\n'
            '  homepage "https://github.com/willaaaaaaaaa/bipara"\n'
            "\n"
            "  depends_on macos: :sonoma\n"
            "\n"
            '  app "Bipara.app"\n'
            "\n"
            "  zap trash: [\n"
            '    "~/Library/Caches/dev.bipara.Bipara",\n'
            '    "~/Library/HTTPStorages/dev.bipara.Bipara",\n'
            '    "~/Library/Preferences/dev.bipara.Bipara.plist",\n'
            '    "~/Library/Saved Application State/dev.bipara.Bipara.savedState",\n'
            "  ]\n"
            "\n"
            "  caveats <<~EOS\n"
            "    Bipara releases are currently ad-hoc signed and not notarized by Apple.\n"
            "    On first launch, if macOS blocks the app because it cannot verify the developer,\n"
            "    open System Settings -> Privacy & Security and click Open Anyway.\n"
            "  EOS\n"
            "end\n"
        )
        self.assertEqual(result.stdout, expected)

    def test_arm64_only_renders_single_sha_and_arm64_dependency(self):
        result = self.run_cli(
            "--version", "0.3.0",
            "--arm64-sha256", ARM64_SHA,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        expected = (
            'cask "bipara" do\n'
            '  version "0.3.0"\n'
            f'  sha256 "{ARM64_SHA}"\n'
            "\n"
            '  url "https://github.com/willaaaaaaaaa/bipara/releases/download/v#{version}/Bipara-#{version}-arm64.dmg"\n'
            '  name "Bipara"\n'
            '  desc "LLM-powered English-Chinese translation and bilingual reading app"\n'
            '  homepage "https://github.com/willaaaaaaaaa/bipara"\n'
            "\n"
            "  depends_on arch: :arm64\n"
            "  depends_on macos: :sonoma\n"
            "\n"
            '  app "Bipara.app"\n'
            "\n"
            "  zap trash: [\n"
            '    "~/Library/Caches/dev.bipara.Bipara",\n'
            '    "~/Library/HTTPStorages/dev.bipara.Bipara",\n'
            '    "~/Library/Preferences/dev.bipara.Bipara.plist",\n'
            '    "~/Library/Saved Application State/dev.bipara.Bipara.savedState",\n'
            "  ]\n"
            "\n"
            "  caveats <<~EOS\n"
            "    Bipara releases are currently ad-hoc signed and not notarized by Apple.\n"
            "    On first launch, if macOS blocks the app because it cannot verify the developer,\n"
            "    open System Settings -> Privacy & Security and click Open Anyway.\n"
            "  EOS\n"
            "end\n"
        )
        self.assertEqual(result.stdout, expected)

    def test_notarized_omits_caveats_for_dual_and_arm64_only(self):
        for extra_args in (["--x86-64-sha256", X86_64_SHA], []):
            with self.subTest(extra_args=extra_args):
                result = self.run_cli(
                    "--version", "1.0.0",
                    "--arm64-sha256", ARM64_SHA,
                    *extra_args,
                    "--notarized",
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn("caveats", result.stdout)
                self.assertNotIn("ad-hoc", result.stdout)
                self.assertTrue(
                    result.stdout.endswith(
                        "  zap trash: [\n"
                        '    "~/Library/Caches/dev.bipara.Bipara",\n'
                        '    "~/Library/HTTPStorages/dev.bipara.Bipara",\n'
                        '    "~/Library/Preferences/dev.bipara.Bipara.plist",\n'
                        '    "~/Library/Saved Application State/dev.bipara.Bipara.savedState",\n'
                        "  ]\n"
                        "end\n"
                    )
                )

    def test_uppercase_sha256_digests_are_normalized_to_lowercase(self):
        upper_arm = "0123456789ABCDEF" * 4
        upper_x86 = "FEDCBA9876543210" * 4
        result = self.run_cli(
            "--version", "0.4.2",
            "--arm64-sha256", upper_arm,
            "--x86-64-sha256", upper_x86,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f'sha256 arm:   "{upper_arm.lower()}",', result.stdout)
        self.assertIn(f'       intel: "{upper_x86.lower()}"', result.stdout)
        self.assertNotIn(upper_arm, result.stdout)
        self.assertNotIn(upper_x86, result.stdout)

    def test_custom_owner_and_repo_update_url_and_homepage(self):
        result = self.run_cli(
            "--version", "0.3.0",
            "--arm64-sha256", ARM64_SHA,
            "--owner", "example-org_1.0",
            "--repo", "bipara.fork-2",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(
            'url "https://github.com/example-org_1.0/bipara.fork-2/releases/download/v#{version}/Bipara-#{version}-arm64.dmg"',
            result.stdout,
        )
        self.assertIn('homepage "https://github.com/example-org_1.0/bipara.fork-2"', result.stdout)

    def test_validation_rejects_invalid_version_sha_owner_and_repo(self):
        invalid_versions = ("v0.3.0", "0.3", "0.3.0-rc.1", "0.3.0+1", "00.3.0", "1.02.0", "1.2.3.4", "", "0.3.0\n")
        for bad_version in invalid_versions:
            with self.subTest(version=bad_version):
                with self.assertRaises(cask_renderer.CaskError):
                    cask_renderer.render_cask(bad_version, ARM64_SHA)

        invalid_shas = ("", "a" * 63, "a" * 65, "g" + "a" * 63, "a" * 64 + "\n", "not-a-sha")
        for bad_sha in invalid_shas:
            with self.subTest(arm64_sha=bad_sha):
                with self.assertRaises(cask_renderer.CaskError):
                    cask_renderer.render_cask("0.3.0", bad_sha)
            with self.subTest(x86_64_sha=bad_sha):
                with self.assertRaises(cask_renderer.CaskError):
                    cask_renderer.render_cask("0.3.0", ARM64_SHA, x86_64_sha256=bad_sha)

        invalid_identifiers = ("", "bad/name", "bad name", "bad;cmd", ".", "..", "owner\ninjected")
        for bad_identifier in invalid_identifiers:
            with self.subTest(owner=bad_identifier):
                with self.assertRaises(cask_renderer.CaskError):
                    cask_renderer.render_cask("0.3.0", ARM64_SHA, owner=bad_identifier)
            with self.subTest(repo=bad_identifier):
                with self.assertRaises(cask_renderer.CaskError):
                    cask_renderer.render_cask("0.3.0", ARM64_SHA, repo=bad_identifier)

    def test_cli_validation_errors_exit_nonzero_without_creating_output(self):
        with tempfile.TemporaryDirectory() as temp:
            missing_dir = Path(temp) / "nested" / "Casks"
            target = missing_dir / "bipara.rb"
            for bad_args in (
                ["--version", "v0.3.0", "--arm64-sha256", ARM64_SHA],
                ["--version", "0.3.0", "--arm64-sha256", "deadbeef"],
                ["--version", "0.3.0", "--arm64-sha256", ARM64_SHA, "--x86-64-sha256", ""],
                ["--version", "0.3.0", "--arm64-sha256", ARM64_SHA, "--owner", "bad/owner"],
                ["--version", "0.3.0", "--arm64-sha256", ARM64_SHA, "--repo", "bad repo"],
            ):
                with self.subTest(bad_args=bad_args):
                    result = self.run_cli(*bad_args, "--output", str(target))
                    self.assertNotEqual(result.returncode, 0)
                    self.assertEqual(result.stdout, "")
                    self.assertIn("render_homebrew_cask:", result.stderr)
                    self.assertFalse(missing_dir.exists())

    def test_output_creates_parent_directories_and_writes_exact_content(self):
        with tempfile.TemporaryDirectory() as temp:
            target = Path(temp) / "tap" / "Casks" / "bipara.rb"
            cli_args = [
                "--version", "0.3.0",
                "--arm64-sha256", ARM64_SHA,
                "--x86-64-sha256", X86_64_SHA,
            ]
            stdout_result = self.run_cli(*cli_args)
            self.assertEqual(stdout_result.returncode, 0, stdout_result.stderr)

            write_result = self.run_cli(*cli_args, "--output", str(target))
            self.assertEqual(write_result.returncode, 0, write_result.stderr)
            self.assertEqual(write_result.stderr, "")
            self.assertEqual(write_result.stdout, f"Wrote Homebrew Cask: {target}\n")
            self.assertEqual(target.read_text(encoding="utf-8"), stdout_result.stdout)
            self.assertEqual([p.name for p in target.parent.iterdir()], ["bipara.rb"])

            overwrite_result = self.run_cli(
                "--version", "0.3.1",
                "--arm64-sha256", ARM64_SHA,
                "--notarized",
                "--output", str(target),
            )
            self.assertEqual(overwrite_result.returncode, 0, overwrite_result.stderr)
            self.assertIn('version "0.3.1"', target.read_text(encoding="utf-8"))
            self.assertNotIn("caveats", target.read_text(encoding="utf-8"))
            self.assertEqual([p.name for p in target.parent.iterdir()], ["bipara.rb"])

    def test_rendered_casks_pass_ruby_syntax_check(self):
        ruby = shutil.which("ruby")
        if ruby is None:
            self.skipTest("ruby is not installed")

        cases = [
            ("dual-ad-hoc", ["--version", "0.3.0", "--arm64-sha256", ARM64_SHA, "--x86-64-sha256", X86_64_SHA]),
            ("dual-notarized", ["--version", "0.3.0", "--arm64-sha256", ARM64_SHA, "--x86-64-sha256", X86_64_SHA, "--notarized"]),
            ("arm64-ad-hoc", ["--version", "0.3.0", "--arm64-sha256", ARM64_SHA]),
            ("arm64-notarized", ["--version", "0.3.0", "--arm64-sha256", ARM64_SHA, "--notarized"]),
        ]
        with tempfile.TemporaryDirectory() as temp:
            for label, args in cases:
                with self.subTest(case=label):
                    cask_path = Path(temp) / f"{label}.rb"
                    render = self.run_cli(*args, "--output", str(cask_path))
                    self.assertEqual(render.returncode, 0, render.stderr)
                    syntax = subprocess.run([ruby, "-c", str(cask_path)], capture_output=True, text=True)
                    self.assertEqual(syntax.returncode, 0, syntax.stderr or syntax.stdout)


if __name__ == "__main__":
    unittest.main()
