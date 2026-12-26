#!/usr/bin/env python3
"""Exercise the build workflow's release and cache isolation on fixtures."""

import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import unittest


ROOT = Path(__file__).resolve().parent.parent
WORKFLOW = ROOT / ".github/workflows/build.yml"


def workflow_step_block(marker):
    lines = WORKFLOW.read_text(encoding="utf-8").splitlines()
    start = next(i for i, line in enumerate(lines) if marker in line)
    block = [lines[start]]
    for line in lines[start + 1 :]:
        if line.startswith("      - name: "):
            break
        block.append(line)
    return "\n".join(block) + "\n"


def workflow_step_run(marker):
    lines = WORKFLOW.read_text(encoding="utf-8").splitlines()
    start = next(i for i, line in enumerate(lines) if marker in line)
    start = next(i for i in range(start + 1, len(lines)) if lines[i].strip() == "run: |")
    result = []
    for line in lines[start + 1 :]:
        if not line.strip():
            result.append("")
        elif line.startswith("          "):
            result.append(line[10:])
        else:
            break
    return "\n".join(result) + "\n"


def version_step():
    return workflow_step_run("id: get_kernel_version")


class BuildProfilesTest(unittest.TestCase):
    def run_version_step(self, profile, arch="x86_64", requested=""):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            mock_bin = root / "bin"
            mock_bin.mkdir()
            git = mock_bin / "git"
            git.write_text("#!/bin/sh\nprintf 'abc refs/tags/7.3.0-xanmod1\\n'\n")
            git.chmod(0o755)
            env = os.environ.copy()
            env.update(
                PATH=str(mock_bin) + os.pathsep + env["PATH"],
                PROFILE=profile,
                ARCH=arch,
                REQUESTED_XANMOD_TAG=requested,
                GITHUB_ENV=str(root / "github_env"),
            )
            result = subprocess.run(["bash", "-c", version_step()], env=env, text=True, capture_output=True)
            content = (root / "github_env").read_text(encoding="utf-8") if (root / "github_env").exists() else ""
            values = dict(line.split("=", 1) for line in content.splitlines())
            return result, values

    def test_standard_and_aggressive_release_and_cache_names_do_not_overlap(self):
        standard, normal = self.run_version_step("standard")
        aggressive, experimental = self.run_version_step("aggressive")
        self.assertEqual(standard.returncode, 0, standard.stderr)
        self.assertEqual(aggressive.returncode, 0, aggressive.stderr)
        self.assertEqual(normal["RELEASE_TAG"], "x86_64-7.3.0")
        self.assertEqual(experimental["RELEASE_TAG"], "aggressive-x86_64-7.3.0")
        self.assertEqual(normal["CACHE_PREFIX"], "ccache-x86_64-7.3-")
        self.assertEqual(experimental["CACHE_PREFIX"], "ccache-aggressive-x86_64-7.3-")
        self.assertFalse(experimental["CACHE_PREFIX"].startswith(normal["CACHE_PREFIX"]))

    def test_coordinator_tag_is_used_for_each_profile(self):
        for profile in ("standard", "aggressive"):
            result, values = self.run_version_step(profile, requested="7.2.12-xanmod2")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(values["XANMOD_TAG"], "7.2.12-xanmod2")
            self.assertEqual(values["KERNEL_VERSION"], "7.2.12")

    def test_invalid_coordinator_tag_is_rejected(self):
        result, values = self.run_version_step("standard", requested="7.3.0-xanmod1\nOTHER=value")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("RELEASE_TAG", values)

    def test_aggressive_arm_build_is_rejected_before_publication(self):
        result, values = self.run_version_step("aggressive", "arm64")
        self.assertNotEqual(result.returncode, 0)
        self.assertNotIn("RELEASE_TAG", values)
        self.assertNotIn("CACHE_PREFIX", values)

    def test_standalone_config_keeps_the_existing_virtualization_options(self):
        standard = (ROOT / "x86-64.config").read_text(encoding="utf-8")
        aggressive = (ROOT / "x86-64-aggressive.config").read_text(encoding="utf-8")
        self.assertEqual(
            aggressive.splitlines(),
            standard.replace('CONFIG_LOCALVERSION=""', 'CONFIG_LOCALVERSION="-aggressive"', 1).splitlines(),
        )

    def test_missing_bbrv3_stops_before_build(self):
        lines = WORKFLOW.read_text(encoding="utf-8").splitlines()
        start = next(i for i, line in enumerate(lines) if "验证 BBRv3 内置" in line)
        start = next(i for i in range(start + 1, len(lines)) if lines[i].strip() == "run: |")
        body = []
        for line in lines[start + 1:]:
            if not line.strip():
                body.append("")
            elif line.startswith("          "):
                body.append(line[10:])
            else:
                break
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            source = root / "net/ipv4/tcp_bbr.c"
            source.parent.mkdir(parents=True)
            env = dict(os.environ, GITHUB_ENV=str(root / "env"))
            source.write_text("#define BBR_VERSION 1\n")
            failed = subprocess.run(["bash", "-c", "\n".join(body)], cwd=root, env=env, capture_output=True, text=True)
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("无法确认 BBRv3", failed.stdout)
            source.write_text("#define BBR_VERSION 3\n")
            passed = subprocess.run(["bash", "-c", "\n".join(body)], cwd=root, env=env, capture_output=True, text=True)
            self.assertEqual(passed.returncode, 0, passed.stderr)

    def test_missing_required_effective_config_stops_build(self):
        text = WORKFLOW.read_text(encoding="utf-8")
        start = text.index("          for required in ", text.index("# These are product guarantees"))
        end = text.index("          done", start) + len("          done")
        check = "\n".join(line[10:] for line in text[start:end].splitlines())
        required = [
            'CONFIG_TCP_CONG_BBR=y',
            'CONFIG_TCP_CONG_CUBIC=y',
            'CONFIG_DEFAULT_TCP_CONG="bbr"',
            'CONFIG_NET_SCH_FQ=y',
            'CONFIG_DEFAULT_NET_SCH="fq"',
            'CONFIG_VIRTIO_NET=y',
            'CONFIG_INET_TCP_DIAG=y',
            'CONFIG_CGROUP_BPF=y',
            'CONFIG_DEBUG_INFO_BTF=y',
        ]
        with tempfile.TemporaryDirectory() as directory:
            config = Path(directory) / ".config"
            config.write_text("\n".join(required) + "\n")
            passed = subprocess.run(["bash", "-c", check], cwd=directory, capture_output=True, text=True)
            self.assertEqual(passed.returncode, 0, passed.stderr)
            config.write_text("\n".join(required[:-1]) + "\n")
            failed = subprocess.run(["bash", "-c", check], cwd=directory, capture_output=True, text=True)
            self.assertNotEqual(failed.returncode, 0)
            self.assertIn("CONFIG_DEBUG_INFO_BTF=y", failed.stdout)

    def test_localversion_kept_empty_in_dotconfig_and_passed_at_make_time(self):
        prep = workflow_step_run("⚙️ 准备内核配置")
        self.assertIn('scripts/config --set-str LOCALVERSION ""', prep)
        self.assertIn("grep -Fxq 'CONFIG_LOCALVERSION=\"\"' .config", prep)
        self.assertNotIn('CONFIG_LOCALVERSION="${BUILD_SUFFIX}', prep)
        self.assertIn('KERNEL_RELEASE=$(make -s LOCALVERSION="${BUILD_SUFFIX}${PROFILE_SUFFIX}" kernelrelease)', prep)

        pkg_block = workflow_step_block("🏗️ 构建内核 Debian 包")
        self.assertIn("LOCALVERSION: ${{ env.BUILD_SUFFIX }}${{ env.PROFILE_SUFFIX }}", pkg_block)
        pkg_run = workflow_step_run("🏗️ 构建内核 Debian 包")
        self.assertIn('LOCALVERSION="${BUILD_SUFFIX}${PROFILE_SUFFIX}"', pkg_run)
        self.assertIsNone(re.search(r'\bmake\b[^\n]*\bLOCALVERSION=(?:\s|$)', pkg_run))

    def test_ccache_max_size_is_5g_and_cleanup_runs_only_on_success(self):
        ccache_run = workflow_step_run("🔧 配置 ccache 编译加速")
        self.assertIn("ccache --max-size=5G", ccache_run)
        self.assertIsNotNone(re.search(r"ccache -p \| grep -E [^\n]+\|\| true", ccache_run))
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            mock_bin = root / "bin"
            mock_bin.mkdir()
            log = root / "ccache.log"
            ccache = mock_bin / "ccache"
            ccache.write_text(
                '#!/bin/sh\n'
                'printf "%s\\n" "$*" >> "$MOCK_CCACHE_LOG"\n'
                'if [ "${1:-}" = "-p" ]; then\n'
                '  printf "max_size = 5.0 GiB\\ncompression = true\\ndepend_mode = true\\ndirect_mode = true\\n"\n'
                'fi\n'
            )
            ccache.chmod(0o755)
            env = dict(os.environ, PATH=str(mock_bin) + os.pathsep + os.environ["PATH"], MOCK_CCACHE_LOG=str(log))
            result = subprocess.run(["bash", "-c", ccache_run], env=env, capture_output=True, text=True)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("--max-size=5G", log.read_text(encoding="utf-8"))
            self.assertIn("max_size = 5.0 GiB", result.stdout)

        cleanup_block = workflow_step_block("🧹 清理旧 ccache 缓存条目")
        self.assertIn("if: success() && inputs.publish == true", cleanup_block)
        self.assertNotIn("always()", cleanup_block)

    def test_toolchain_upgrade_uses_retry_follow_redirects_and_exact_ccache_glibc_asset(self):
        deps_run = workflow_step_run("🔧 安装构建依赖（最新版工具链）")
        gh_latest_match = re.search(r"gh_latest\(\) \{\n.*?\n\}", deps_run, re.DOTALL)
        self.assertIsNotNone(gh_latest_match)
        gh_latest_fn = gh_latest_match.group(0)
        self.assertIn("curl -sfL --retry 3", gh_latest_fn)

        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            mock_bin = root / "bin"
            mock_bin.mkdir()
            curl_log = root / "curl.log"
            curl = mock_bin / "curl"
            curl.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> "$MOCK_CURL_LOG"\nprintf \'{"tag_name":"v1.5.7"}\\n\'\n')
            curl.chmod(0o755)
            env = dict(os.environ, PATH=str(mock_bin) + os.pathsep + os.environ["PATH"], MOCK_CURL_LOG=str(curl_log))
            res = subprocess.run(
                ["bash", "-c", f'GH_API="Authorization: Bearer x"\n{gh_latest_fn}\ngh_latest facebook/zstd'],
                env=env,
                capture_output=True,
                text=True,
            )
            self.assertEqual(res.returncode, 0, res.stderr)
            self.assertEqual(res.stdout.strip(), "1.5.7")
            logged = curl_log.read_text(encoding="utf-8")
            self.assertIn("-sfL", logged)
            self.assertIn("--retry 3", logged)

        start = deps_run.index("CCACHE_URL=$(")
        end = deps_run.index("\n", deps_run.index('<<< "$CCACHE_JSON")', start))
        ccache_select = deps_run[start:end]

        assets_with_glibc = {
            "assets": [
                {"browser_download_url": "https://example.test/ccache-4.14.4-linux-x86_64-glibc.tar.xz.minisig"},
                {"browser_download_url": "https://example.test/ccache-4.14.4-linux-x86_64.tar.xz"},
                {"browser_download_url": "https://example.test/ccache-4.14.4-linux-x86_64-glibc.tar.xz"},
            ]
        }
        res_glibc = subprocess.run(
            ["bash", "-c", f'CCACHE_VER="4.14.4" CCACHE_ARCH="x86_64"\n{ccache_select}\nprintf "%s\\n" "$CCACHE_URL"'],
            env=dict(os.environ, CCACHE_JSON=json.dumps(assets_with_glibc)),
            capture_output=True,
            text=True,
        )
        self.assertEqual(res_glibc.returncode, 0, res_glibc.stderr)
        self.assertEqual(
            res_glibc.stdout.strip(),
            "https://example.test/ccache-4.14.4-linux-x86_64-glibc.tar.xz",
        )

        assets_fallback = {
            "assets": [
                {"browser_download_url": "https://example.test/ccache-4.14.4-linux-x86_64.tar.xz.minisig"},
                {"browser_download_url": "https://example.test/ccache-4.14.4-linux-x86_64.tar.xz"},
            ]
        }
        res_fallback = subprocess.run(
            ["bash", "-c", f'CCACHE_VER="4.14.4" CCACHE_ARCH="x86_64"\n{ccache_select}\nprintf "%s\\n" "$CCACHE_URL"'],
            env=dict(os.environ, CCACHE_JSON=json.dumps(assets_fallback)),
            capture_output=True,
            text=True,
        )
        self.assertEqual(res_fallback.returncode, 0, res_fallback.stderr)
        self.assertEqual(
            res_fallback.stdout.strip(),
            "https://example.test/ccache-4.14.4-linux-x86_64.tar.xz",
        )

        res_null_assets = subprocess.run(
            ["bash", "-c", f'CCACHE_VER="4.14.4" CCACHE_ARCH="x86_64"\n{ccache_select}\nprintf "%s\\n" "$CCACHE_URL"'],
            env=dict(os.environ, CCACHE_JSON=json.dumps({"assets": None})),
            capture_output=True,
            text=True,
        )
        self.assertEqual(res_null_assets.returncode, 0, res_null_assets.stderr)
        self.assertEqual(res_null_assets.stdout.strip(), "")

    def test_release_api_calls_use_retry_and_timeouts(self):
        release_run = workflow_step_run("🔄 更新 Release 说明")
        curl_cmds = re.findall(r"curl\s+-sf\b[^\n]*(?:\\\n[^\n]*)*", release_run)
        self.assertEqual(len(curl_cmds), 2)
        for cmd in curl_cmds:
            self.assertIn("--retry 3", cmd)
            self.assertIn("--connect-timeout 15", cmd)
            self.assertIn("--max-time 60", cmd)


if __name__ == "__main__":
    unittest.main()
